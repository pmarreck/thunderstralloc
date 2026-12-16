//! Size-class arithmetic shared by every cache in a pool.
//!
//! Requests are measured in 16-byte units. A class maps a unit count to the
//! smallest class capacity that holds it. The mapping depends only on the
//! spacing and the request, so any cache with the same spacing computes the
//! same capacity when a block is released.

/// Bytes per unit. Cached blocks use this alignment.
pub const UNIT: usize = 16;

/// Largest cacheable request, in units (16 MiB).
pub const MAX_UNITS: u32 = 1 << 20;

/// Upper bound on the number of classes for any spacing up to `MAX_UNITS`.
pub const MAX_CLASSES: usize = 96;

/// How class capacities grow.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Spacing {
    /// One class per power of two.
    Pow2,
    /// Four classes per doubling above four units.
    Quarter,
    /// Fibonacci capacities: 1, 2, 3, 5, 8, 13, ... units.
    Fibonacci,
}

/// Units needed for `len` bytes. Requires `1 <= len <= MAX_UNITS * UNIT`.
pub const fn units_for(len: usize) -> u32 {
    debug_assert!(len >= 1 && len <= MAX_UNITS as usize * UNIT);
    len.div_ceil(UNIT) as u32
}

/// Index of the smallest class whose capacity holds `units`.
pub const fn index(spacing: Spacing, units: u32) -> u8 {
    debug_assert!(units >= 1 && units <= MAX_UNITS);
    match spacing {
        Spacing::Pow2 => (32 - (units - 1).leading_zeros()) as u8,
        Spacing::Quarter => quarter_index(units),
        Spacing::Fibonacci => fibonacci_index(units),
    }
}

/// Capacity in units of class `i`.
pub const fn capacity(spacing: Spacing, i: u8) -> u32 {
    match spacing {
        Spacing::Pow2 => 1 << i,
        Spacing::Quarter => quarter_capacity(i),
        Spacing::Fibonacci => FIBONACCI_CAPS[i as usize],
    }
}

/// Number of classes needed to cover requests up to `units`.
pub const fn count(spacing: Spacing, units: u32) -> usize {
    index(spacing, units) as usize + 1
}

const fn quarter_index(units: u32) -> u8 {
    if units <= 4 {
        return (units - 1) as u8;
    }
    let k = 31 - (units - 1).leading_zeros();
    let sub = ((units - 1 - (1 << k)) >> (k - 2)) + 1;
    (4 + (k - 2) * 4 + (sub - 1)) as u8
}

const fn quarter_capacity(i: u8) -> u32 {
    if i < 4 {
        return i as u32 + 1;
    }
    let j = i as u32 - 4;
    let k = j / 4 + 2;
    let sub = j % 4 + 1;
    (1 << k) + (sub << (k - 2))
}

const FIBONACCI_CAPS: [u32; MAX_CLASSES] = {
    let mut caps = [u32::MAX; MAX_CLASSES];
    caps[0] = 1;
    caps[1] = 2;
    let mut n = 2;
    while caps[n - 1] < MAX_UNITS {
        caps[n] = caps[n - 1] + caps[n - 2];
        n += 1;
    }
    caps
};

const fn fibonacci_index(units: u32) -> u8 {
    let mut i = 0;
    while FIBONACCI_CAPS[i] < units {
        i += 1;
    }
    i as u8
}

#[cfg(test)]
mod tests {
    use super::{MAX_CLASSES, MAX_UNITS, Spacing, capacity, count, index};

    const ALL: [Spacing; 3] = [Spacing::Pow2, Spacing::Quarter, Spacing::Fibonacci];

    // Independent oracle: build each table the way the feasibility study did,
    // by walking capacities upward.
    fn reference(spacing: Spacing) -> Vec<u32> {
        let mut table = vec![0; 1025];
        let (mut prev, mut cap) = (0u32, 1u32);
        for (n, slot) in table.iter_mut().enumerate().skip(1) {
            if n as u32 > cap {
                let next = match spacing {
                    Spacing::Pow2 => cap * 2,
                    Spacing::Quarter => cap + (1u32 << cap.ilog2()).div_ceil(4),
                    Spacing::Fibonacci => cap + prev.max(1),
                };
                prev = cap;
                cap = next;
            }
            *slot = cap;
        }
        table
    }

    #[test]
    fn capacities_match_the_feasibility_tables() {
        for spacing in ALL {
            let table = reference(spacing);
            for n in 1..=1024u32 {
                assert_eq!(
                    table[n as usize],
                    capacity(spacing, index(spacing, n)),
                    "{spacing:?} {n}"
                );
            }
        }
    }

    #[test]
    fn each_class_is_the_smallest_that_fits() {
        for spacing in ALL {
            let mut previous = 0u8;
            for u in 1..=MAX_UNITS {
                let i = index(spacing, u);
                assert!((i as usize) < MAX_CLASSES);
                assert!(capacity(spacing, i) >= u);
                if i > 0 {
                    assert!(capacity(spacing, i - 1) < u);
                }
                assert!(i == previous || i == previous + 1);
                previous = i;
            }
        }
    }

    #[test]
    fn known_capacities() {
        assert_eq!(capacity(Spacing::Quarter, index(Spacing::Quarter, 9)), 10);
        assert_eq!(capacity(Spacing::Quarter, index(Spacing::Quarter, 11)), 12);
        assert_eq!(
            capacity(Spacing::Fibonacci, index(Spacing::Fibonacci, 9)),
            13
        );
        assert_eq!(capacity(Spacing::Pow2, index(Spacing::Pow2, 9)), 16);
        assert_eq!(count(Spacing::Quarter, 1024), 36);
        assert_eq!(count(Spacing::Pow2, 1024), 11);
    }
}
