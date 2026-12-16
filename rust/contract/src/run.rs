//! Runs one scenario against the public API and checks the oracle after
//! every step.
#![allow(unsafe_code)]

use crate::recorder::Recorder;
use crate::scenario::{Key, Op, Scenario, Step, Target};
use std::alloc::Layout;
use std::collections::{HashMap, HashSet};
use std::mem::ManuallyDrop;
use std::ptr::NonNull;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::thread::{Scope, ScopedJoinHandle};
use thunderstralloc::{AuditError, Cache, Pool, Stats};

type P = Pool<Recorder>;

enum Cmd {
    Alloc(Layout),
    Free(usize, Layout),
    Realloc(usize, Layout, usize),
    Stats,
    Audit,
    Trim,
    /// Leave without tearing the cache down: a failed scenario may have
    /// corrupted it.
    Abandon,
}

enum Reply {
    Ptr(Option<usize>),
    Stats(Stats),
    Audit(Result<Vec<(usize, usize)>, AuditError>),
    Done,
}

struct Worker<'scope> {
    tx: Sender<Cmd>,
    rx: Receiver<Reply>,
    handle: ScopedJoinHandle<'scope, ()>,
}

fn ptr(addr: usize) -> NonNull<u8> {
    NonNull::new(addr as *mut u8).expect("live blocks are non-null")
}

fn serve(pool: &P, rx: Receiver<Cmd>, tx: Sender<Reply>) {
    let mut cache = Cache::new(pool);
    for cmd in rx {
        let reply = match cmd {
            Cmd::Abandon => {
                std::mem::forget(cache);
                return;
            }
            Cmd::Alloc(l) => Reply::Ptr(cache.allocate(l).ok().map(|p| p.as_ptr() as usize)),
            Cmd::Free(a, l) => {
                // SAFETY: the runner sends only live blocks of this pool with their layouts.
                unsafe { cache.deallocate(ptr(a), l) };
                Reply::Done
            }
            Cmd::Realloc(a, l, n) => Reply::Ptr(
                // SAFETY: the runner sends only live blocks of this pool with their layouts.
                unsafe { cache.reallocate(ptr(a), l, n) }
                    .ok()
                    .map(|p| p.as_ptr() as usize),
            ),
            Cmd::Stats => Reply::Stats(cache.stats()),
            Cmd::Audit => Reply::Audit(cache.audit()),
            Cmd::Trim => {
                cache.trim();
                Reply::Done
            }
        };
        tx.send(reply)
            .expect("runner listens until the worker exits");
    }
}

struct Live {
    addr: usize,
    size: usize,
    align: usize,
    seed: u8,
}

fn pattern(seed: u8, i: usize) -> u8 {
    seed.wrapping_add((i as u8).wrapping_mul(7))
}

fn fill(l: &Live, from: usize) {
    // SAFETY: l describes a live block of at least l.size bytes owned by the runner.
    let bytes = unsafe { std::slice::from_raw_parts_mut(l.addr as *mut u8, l.size) };
    for (i, b) in bytes.iter_mut().enumerate().skip(from) {
        *b = pattern(l.seed, i);
    }
}

fn intact(l: &Live) -> bool {
    // SAFETY: as in fill.
    let bytes = unsafe { std::slice::from_raw_parts(l.addr as *const u8, l.size) };
    bytes
        .iter()
        .enumerate()
        .all(|(i, &b)| b == pattern(l.seed, i))
}

struct State<'p, 'scope> {
    pool: &'p P,
    main: ManuallyDrop<Cache<'p, Recorder>>,
    workers: HashMap<String, Worker<'scope>>,
    live: HashMap<String, Live>,
    addrs: HashMap<String, usize>,
    before: HashMap<String, usize>,
    seed: u8,
}

impl<'p, 'scope> State<'p, 'scope>
where
    'p: 'scope,
{
    fn worker(&self, w: &str) -> Result<&Worker<'scope>, String> {
        self.workers
            .get(w)
            .ok_or_else(|| format!("no worker {w:?}"))
    }

    fn ask(&self, w: &str, cmd: Cmd) -> Result<Reply, String> {
        let worker = self.worker(w)?;
        worker.tx.send(cmd).map_err(|_| "worker stopped")?;
        worker.rx.recv().map_err(|_| "worker stopped".into())
    }

    fn alloc(&mut self, t: &Target, l: Layout) -> Result<Option<usize>, String> {
        let addr = |r: Result<NonNull<u8>, _>| r.ok().map(|p| p.as_ptr() as usize);
        Ok(match t {
            Target::Main => addr(self.main.allocate(l)),
            Target::Pool => addr(self.pool.allocate(l)),
            Target::Worker(w) => match self.ask(w, Cmd::Alloc(l))? {
                Reply::Ptr(p) => p,
                _ => return Err("unexpected reply".into()),
            },
        })
    }

    fn free(&mut self, t: &Target, a: usize, l: Layout) -> Result<(), String> {
        match t {
            // SAFETY: a is a live block of this pool allocated with l.
            Target::Main => unsafe { self.main.deallocate(ptr(a), l) },
            // SAFETY: as above.
            Target::Pool => unsafe { self.pool.deallocate(ptr(a), l) },
            Target::Worker(w) => {
                self.ask(w, Cmd::Free(a, l))?;
            }
        }
        Ok(())
    }

    fn realloc(
        &mut self,
        t: &Target,
        a: usize,
        l: Layout,
        n: usize,
    ) -> Result<Option<usize>, String> {
        let addr = |r: Result<NonNull<u8>, _>| r.ok().map(|p| p.as_ptr() as usize);
        Ok(match t {
            // SAFETY: a is a live block of this pool allocated with l.
            Target::Main => addr(unsafe { self.main.reallocate(ptr(a), l, n) }),
            // SAFETY: as above.
            Target::Pool => addr(unsafe { self.pool.reallocate(ptr(a), l, n) }),
            Target::Worker(w) => match self.ask(w, Cmd::Realloc(a, l, n))? {
                Reply::Ptr(p) => p,
                _ => return Err("unexpected reply".into()),
            },
        })
    }

    fn stats(&self, t: &Target) -> Result<Stats, String> {
        match t {
            Target::Main => Ok(self.main.stats()),
            Target::Pool => Err("the pool has no cache counters".into()),
            Target::Worker(w) => match self.ask(w, Cmd::Stats)? {
                Reply::Stats(s) => Ok(s),
                _ => Err("unexpected reply".into()),
            },
        }
    }

    fn step(&mut self, scope: &'scope Scope<'scope, '_>, step: &Step) -> Result<(), String> {
        let t = &step.target;
        match &step.op {
            Op::Alloc {
                name,
                size,
                align,
                fails,
            } => {
                if self.live.contains_key(name) {
                    return Err(format!("{name} is already live"));
                }
                let l = Layout::from_size_align(*size, *align).map_err(|e| e.to_string())?;
                match (self.alloc(t, l)?, fails) {
                    (Some(addr), false) => {
                        self.seed = self.seed.wrapping_add(1);
                        let live = Live {
                            addr,
                            size: *size,
                            align: *align,
                            seed: self.seed,
                        };
                        fill(&live, 0);
                        self.addrs.insert(name.clone(), addr);
                        self.live.insert(name.clone(), live);
                    }
                    (None, true) => {}
                    (Some(_), true) => {
                        return Err("allocation succeeded but was expected to fail".into());
                    }
                    (None, false) => return Err("allocation failed".into()),
                }
            }
            Op::Free { name } => {
                let l = self
                    .live
                    .remove(name)
                    .ok_or_else(|| format!("{name} is not live"))?;
                if !intact(&l) {
                    return Err(format!("{name} lost its contents before release"));
                }
                let layout = Layout::from_size_align(l.size, l.align).map_err(|e| e.to_string())?;
                self.free(t, l.addr, layout)?;
            }
            Op::Realloc { name, size, fails } => {
                let l = self
                    .live
                    .get(name)
                    .ok_or_else(|| format!("{name} is not live"))?;
                let (addr, old, align) = (l.addr, l.size, l.align);
                let layout = Layout::from_size_align(old, align).map_err(|e| e.to_string())?;
                match (self.realloc(t, addr, layout, *size)?, fails) {
                    (Some(new), false) => {
                        let l = self.live.get_mut(name).expect("checked above");
                        l.addr = new;
                        l.size = *size;
                        if !intact(&Live {
                            size: old.min(*size),
                            ..*l
                        }) {
                            return Err(format!("{name} lost its contents when resized"));
                        }
                        fill(l, old.min(*size));
                        self.before.insert(name.clone(), addr);
                        self.addrs.insert(name.clone(), new);
                    }
                    (None, true) => {}
                    (Some(_), true) => {
                        return Err("reallocation succeeded but was expected to fail".into());
                    }
                    (None, false) => return Err("reallocation failed".into()),
                }
            }
            Op::Trim => match t {
                Target::Main => self.main.trim(),
                Target::Worker(w) => {
                    self.ask(w, Cmd::Trim)?;
                }
                Target::Pool => return Err("the pool holds nothing to trim".into()),
            },
            Op::Expect(pairs) => {
                for &(key, want) in pairs {
                    let got = if key.is_backing() {
                        self.backing(key)
                    } else {
                        cache_key(&self.stats(t)?, key)
                    };
                    if got != want {
                        return Err(format!("{key:?}: expected {want}, found {got}"));
                    }
                }
            }
            Op::Fail(n) => self.pool.backing().fail_next(*n),
            Op::Worker(w) => {
                if self.workers.contains_key(w) {
                    return Err(format!("worker {w} already exists"));
                }
                let (cmd_tx, cmd_rx) = channel();
                let (reply_tx, reply_rx) = channel();
                let pool = self.pool;
                let handle = scope.spawn(move || serve(pool, cmd_rx, reply_tx));
                self.workers.insert(
                    w.clone(),
                    Worker {
                        tx: cmd_tx,
                        rx: reply_rx,
                        handle,
                    },
                );
            }
            Op::Exit(w) => {
                let worker = self
                    .workers
                    .remove(w)
                    .ok_or_else(|| format!("no worker {w:?}"))?;
                drop(worker.tx);
                worker
                    .handle
                    .join()
                    .map_err(|_| format!("worker {w} panicked"))?;
            }
            Op::Same(a, b) | Op::Differ(a, b) => {
                let (x, y) = (self.addr(a)?, self.addr(b)?);
                let same = matches!(step.op, Op::Same(..));
                if (x == y) != same {
                    return Err(format!("{a} and {b} are at {x:#x} and {y:#x}"));
                }
            }
            Op::Moved(a) | Op::Stayed(a) => {
                let before = *self
                    .before
                    .get(a)
                    .ok_or_else(|| format!("{a} was never reallocated"))?;
                let moved = matches!(step.op, Op::Moved(..));
                if (before != self.addr(a)?) != moved {
                    return Err(format!(
                        "{a} {} at {before:#x}",
                        if moved { "stayed" } else { "moved" }
                    ));
                }
            }
        }
        Ok(())
    }

    fn addr(&self, name: &str) -> Result<usize, String> {
        self.addrs
            .get(name)
            .copied()
            .ok_or_else(|| format!("{name} was never allocated"))
    }

    fn backing(&self, key: Key) -> u64 {
        let blocks = self.pool.backing().blocks();
        match key {
            Key::BackingAllocs => self.pool.backing().allocs(),
            Key::BackingFrees => self.pool.backing().frees(),
            Key::BackingLiveBlocks => blocks.len() as u64,
            Key::BackingLiveBytes => blocks.iter().map(|&(_, s)| s as u64).sum(),
            _ => unreachable!("cache key"),
        }
    }

    /// The oracle: conservation, nonoverlap and contents, from the recorder's
    /// view of the backing allocator rather than the library's arithmetic.
    fn check(&self) -> Result<(), String> {
        let violations = self.pool.backing().violations();
        if !violations.is_empty() {
            return Err(violations.join("; "));
        }
        let blocks = self.pool.backing().blocks();
        for w in blocks.windows(2) {
            if w[0].0 + w[0].1 > w[1].0 {
                return Err(format!(
                    "backing blocks at {:#x} and {:#x} overlap",
                    w[0].0, w[1].0
                ));
            }
        }
        let sizes: HashMap<usize, usize> = blocks.iter().copied().collect();
        let mut held = HashSet::new();
        let mut held_bytes = 0u64;
        for (name, l) in &self.live {
            match sizes.get(&l.addr) {
                Some(&s) if s >= l.size => held_bytes += s as u64,
                Some(&s) => {
                    return Err(format!(
                        "{name} needs {} bytes but its block has {s}",
                        l.size
                    ));
                }
                None => {
                    return Err(format!(
                        "{name} is not at the start of a live backing block"
                    ));
                }
            }
            if !held.insert(l.addr) {
                return Err(format!(
                    "{name} shares a block with another live allocation"
                ));
            }
            if l.addr % l.align != 0 {
                return Err(format!("{name} is misaligned"));
            }
            if !intact(l) {
                return Err(format!("{name} lost its contents"));
            }
        }
        let mut idle = self.main.stats();
        let mut idle_list = self
            .main
            .audit()
            .map_err(|e| format!("main cache: {e:?}"))?;
        for w in self.workers.keys() {
            let s = self.stats(&Target::Worker(w.clone()))?;
            idle.idle_blocks += s.idle_blocks;
            idle.idle_bytes += s.idle_bytes;
            match self.ask(w, Cmd::Audit)? {
                Reply::Audit(r) => idle_list.extend(r.map_err(|e| format!("worker {w}: {e:?}"))?),
                _ => return Err("unexpected reply".into()),
            }
        }
        // Each idle block is a whole live backing block that no live
        // allocation holds, listed once across all caches.
        let mut listed = HashSet::new();
        for &(addr, bytes) in &idle_list {
            if sizes.get(&addr) != Some(&bytes) {
                return Err(format!(
                    "idle block {addr:#x} of {bytes} bytes is not a live backing block"
                ));
            }
            if held.contains(&addr) || !listed.insert(addr) {
                return Err(format!(
                    "idle block {addr:#x} is also in use or listed twice"
                ));
            }
        }
        if idle_list.len() as u64 != idle.idle_blocks {
            return Err(format!(
                "{} idle blocks listed, {} counted",
                idle_list.len(),
                idle.idle_blocks
            ));
        }
        let total: u64 = blocks.iter().map(|&(_, s)| s as u64).sum();
        let spare_blocks = (blocks.len() - held.len()) as u64;
        if spare_blocks != idle.idle_blocks || total - held_bytes != idle.idle_bytes {
            return Err(format!(
                "conservation: {spare_blocks} unheld blocks of {} bytes, caches report {} of {}",
                total - held_bytes,
                idle.idle_blocks,
                idle.idle_bytes
            ));
        }
        Ok(())
    }
}

fn cache_key(s: &Stats, key: Key) -> u64 {
    match key {
        Key::Hits => s.hits,
        Key::Misses => s.misses,
        Key::Passthrough => s.passthrough,
        Key::Released => s.released,
        Key::IdleBlocks => s.idle_blocks,
        Key::IdleBytes => s.idle_bytes,
        Key::PeakIdleBytes => s.peak_idle_bytes,
        Key::BackingAllocs | Key::BackingFrees | Key::BackingLiveBlocks | Key::BackingLiveBytes => {
            unreachable!("backing key")
        }
    }
}

/// Run a scenario. Errors name the failing line.
pub fn run(s: &Scenario) -> Result<(), String> {
    let pool =
        Pool::new(Recorder::default(), s.policy).map_err(|_| "invalid policy".to_string())?;
    std::thread::scope(|scope| {
        let mut state = State {
            pool: &pool,
            main: ManuallyDrop::new(Cache::new(&pool)),
            workers: HashMap::new(),
            live: HashMap::new(),
            addrs: HashMap::new(),
            before: HashMap::new(),
            seed: 0,
        };
        for step in &s.steps {
            if let Err(e) = state.step(scope, step).and_then(|()| state.check()) {
                // Leak the caches: after a violation their state is suspect.
                for (_, w) in state.workers.drain() {
                    let _ = w.tx.send(Cmd::Abandon);
                    let _ = w.handle.join();
                }
                return Err(format!("line {}: {e}", step.line));
            }
        }
        if let Some(name) = state.workers.keys().next() {
            return Err(format!("worker {name} never exited"));
        }
        if let Some(name) = state.live.keys().next() {
            return Err(format!("{name} is still live at the end"));
        }
        drop(ManuallyDrop::into_inner(state.main));
        Ok(())
    })
}
