#![allow(unsafe_code)]

use super::*;

fn leaked(config: Config) -> &'static Recorder {
    Box::leak(Box::new(Recorder::new(config).expect("recorder")))
}

#[test]
fn invalid_configurations_are_refused() {
    let wrong = Config {
        abi_version: ABI_VERSION + 1,
        ..Config::default()
    };
    assert_eq!(Recorder::new(wrong).err(), Some(Error::Version));
    let zero = Config {
        max_threads: 0,
        ..Config::default()
    };
    assert_eq!(Recorder::new(zero).err(), Some(Error::Config));
}

#[test]
fn operations_are_recorded_only_while_started() {
    let rec = Recording::new(System);
    let r = leaked(Config {
        max_events: 64,
        max_live: 64,
        ..Config::default()
    });
    let small = Layout::from_size_align(100, 8).unwrap();
    let wide = Layout::from_size_align(3000, 64).unwrap();
    // SAFETY: every block is released once with its own layout.
    unsafe {
        let before = rec.alloc(small);
        rec.start(r);
        let a = rec.alloc(small);
        let b = rec.alloc_zeroed(wide);
        assert!(core::slice::from_raw_parts(b, 3000).iter().all(|&x| x == 0));
        let a2 = rec.realloc(a, small, 20000);
        rec.dealloc(b, wide);
        rec.dealloc(before, small); // never recorded as allocated
        rec.stop();
        rec.dealloc(a2, Layout::from_size_align(20000, 8).unwrap());
    }
    let s = r.summary();
    assert_eq!(
        (s.allocs, s.frees, s.reallocs, s.unknown_frees),
        (2, 2, 1, 1)
    );
    assert_eq!((s.live_blocks, s.live_bytes), (1, 20000));
    assert_eq!(s.peak_live_bytes, 23000);
    assert_eq!((s.overaligned, s.large, s.threads), (1, 0, 1));
    assert_eq!(s.sizes[6] + s.sizes[11], 2);
}

#[test]
fn releases_on_another_thread_count_as_transfers() {
    let rec: &'static Recording<System> = Box::leak(Box::new(Recording::new(System)));
    let r = leaked(Config {
        max_events: 64,
        max_live: 64,
        ..Config::default()
    });
    rec.start(r);
    let layout = Layout::from_size_align(64, 16).unwrap();
    // SAFETY: the block is released once, on the other thread.
    let p = unsafe { rec.alloc(layout) } as usize;
    std::thread::spawn(move || {
        // SAFETY: the block from above, released once.
        unsafe { rec.dealloc(p as *mut u8, layout) }
    })
    .join()
    .unwrap();
    let s = r.summary();
    assert_eq!((s.transfers, s.threads, s.live_blocks), (1, 2, 0));
}

#[test]
fn the_export_has_the_documented_header() {
    let rec = Recording::new(System);
    let r = leaked(Config {
        max_events: 64,
        max_live: 64,
        ..Config::default()
    });
    rec.start(r);
    r.phase(3);
    let layout = Layout::from_size_align(48, 16).unwrap();
    // SAFETY: released once with its layout.
    unsafe { rec.dealloc(rec.alloc(layout), layout) };
    let out = r.export();
    let header = 16 + size_of::<Summary>();
    assert_eq!(out.len(), header + 3 * 12);
    assert_eq!(&out[..4], b"TSA1");
    assert_eq!(
        u32::from_le_bytes(out[8..12].try_into().unwrap()) as usize,
        header
    );
    // Events: phase 3, alloc of object 0 (48 bytes, align 2^4), its release.
    let e = &out[header..];
    assert_eq!(e[0..12], [4, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0]);
    assert_eq!(e[12..24], [1, 0, 4, 0, 0, 0, 0, 0, 48, 0, 0, 0]);
    assert_eq!(e[24..36], [2, 0, 4, 0, 0, 0, 0, 0, 48, 0, 0, 0]);
    let mut small = [0u8; 8];
    assert_eq!(r.export_into(&mut small), Err(out.len()));
}

#[test]
fn a_borrowed_recorder_records_for_the_wrappers_lifetime() {
    let r = Recorder::new(Config {
        max_events: 64,
        max_live: 64,
        ..Config::default()
    })
    .unwrap();
    let layout = Layout::from_size_align(256, 16).unwrap();
    {
        let rec = Recorded::new(System, &r);
        // SAFETY: released once with its layout.
        unsafe { rec.dealloc(rec.alloc(layout), layout) };
    }
    let s = r.summary();
    assert_eq!((s.allocs, s.frees, s.live_blocks), (1, 1, 0));
}
