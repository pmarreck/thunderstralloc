//! Parser for the shared scenario format described in contract/README.md.

use thunderstralloc::{Policy, Spacing};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Key {
    Hits,
    Misses,
    Passthrough,
    Released,
    IdleBlocks,
    IdleBytes,
    PeakIdleBytes,
    BackingAllocs,
    BackingFrees,
    BackingLiveBlocks,
    BackingLiveBytes,
}

impl Key {
    fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "hits" => Self::Hits,
            "misses" => Self::Misses,
            "passthrough" => Self::Passthrough,
            "released" => Self::Released,
            "idle_blocks" => Self::IdleBlocks,
            "idle_bytes" => Self::IdleBytes,
            "peak_idle_bytes" => Self::PeakIdleBytes,
            "backing_allocs" => Self::BackingAllocs,
            "backing_frees" => Self::BackingFrees,
            "backing_live_blocks" => Self::BackingLiveBlocks,
            "backing_live_bytes" => Self::BackingLiveBytes,
            _ => return None,
        })
    }

    /// True for counters that belong to the whole process, not one cache.
    pub fn is_backing(self) -> bool {
        matches!(
            self,
            Self::BackingAllocs
                | Self::BackingFrees
                | Self::BackingLiveBlocks
                | Self::BackingLiveBytes
        )
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Target {
    Main,
    Pool,
    Worker(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Op {
    Alloc {
        name: String,
        size: usize,
        align: usize,
        fails: bool,
    },
    Free {
        name: String,
    },
    Realloc {
        name: String,
        size: usize,
        fails: bool,
    },
    Trim,
    Expect(Vec<(Key, u64)>),
    Fail(u32),
    Worker(String),
    Exit(String),
    Same(String, String),
    Differ(String, String),
    Moved(String),
    Stayed(String),
}

#[derive(Clone, Debug)]
pub struct Step {
    pub line: usize,
    pub target: Target,
    pub op: Op,
}

#[derive(Clone, Debug)]
pub struct Scenario {
    pub policy: Policy,
    pub steps: Vec<Step>,
}

fn number<T: std::str::FromStr>(s: &str) -> Result<T, String> {
    s.parse()
        .map_err(|_| format!("expected a number, found {s:?}"))
}

fn preset(name: &str) -> Result<Policy, String> {
    Ok(match name {
        "native" => Policy::NATIVE,
        "last_block" => Policy::LAST_BLOCK,
        "pow1" => Policy::POW1,
        "pow64" => Policy::POW64,
        "powcap" => Policy::POWCAP,
        "quarter64" => Policy::QUARTER64,
        "quartercap" => Policy::QUARTERCAP,
        "fib64" => Policy::FIB64,
        "hybrid" => Policy::HYBRID,
        _ => return Err(format!("unknown policy {name:?}")),
    })
}

fn policy(tokens: &[&str]) -> Result<Policy, String> {
    let (name, keys) = tokens.split_first().ok_or("policy needs a preset")?;
    let mut p = preset(name)?;
    for kv in keys {
        let (k, v) = kv
            .split_once('=')
            .ok_or_else(|| format!("expected KEY=VALUE, found {kv:?}"))?;
        match k {
            "spacing" => {
                p.spacing = match v {
                    "pow2" => Spacing::Pow2,
                    "quarter" => Spacing::Quarter,
                    "fibonacci" => Spacing::Fibonacci,
                    _ => return Err(format!("unknown spacing {v:?}")),
                }
            }
            "blocks" => p.blocks_per_class = number(v)?,
            "class_bytes" => p.bytes_per_class = number(v)?,
            "last" => p.last = number::<u8>(v)? != 0,
            "max_size" => p.max_size = number(v)?,
            "idle_bytes" => p.max_idle_bytes = number(v)?,
            _ => return Err(format!("unknown policy key {k:?}")),
        }
    }
    Ok(p)
}

fn op(tokens: &[&str]) -> Result<Op, String> {
    let name = |i: usize| -> Result<String, String> {
        tokens
            .get(i)
            .map(|s| s.to_string())
            .ok_or_else(|| format!("{} needs a name", tokens[0]))
    };
    let arity = |n: usize| -> Result<(), String> {
        if tokens.len() == n {
            Ok(())
        } else {
            Err(format!("{} takes {} argument(s)", tokens[0], n - 1))
        }
    };
    Ok(match tokens[0] {
        "alloc" => {
            let size: usize = number(tokens.get(2).ok_or("alloc needs a size")?)?;
            if size == 0 {
                return Err("sizes must be positive".into());
            }
            let (mut align, mut fails): (usize, bool) = (16, false);
            for t in &tokens[3..] {
                match t.split_once('=') {
                    Some(("align", v)) => align = number(v)?,
                    None if *t == "fails" => fails = true,
                    _ => return Err(format!("unexpected {t:?}")),
                }
            }
            if !align.is_power_of_two() {
                return Err("alignment must be a power of two".into());
            }
            Op::Alloc {
                name: name(1)?,
                size,
                align,
                fails,
            }
        }
        "realloc" => {
            let size: usize = number(tokens.get(2).ok_or("realloc needs a size")?)?;
            let fails = match tokens.get(3) {
                None => false,
                Some(&"fails") if tokens.len() == 4 => true,
                Some(t) => return Err(format!("unexpected {t:?}")),
            };
            if size == 0 {
                return Err("sizes must be positive".into());
            }
            Op::Realloc {
                name: name(1)?,
                size,
                fails,
            }
        }
        "free" => {
            arity(2)?;
            Op::Free { name: name(1)? }
        }
        "trim" => {
            arity(1)?;
            Op::Trim
        }
        "expect" => {
            let mut pairs = Vec::new();
            for kv in &tokens[1..] {
                let (k, v) = kv
                    .split_once('=')
                    .ok_or_else(|| format!("expected KEY=VALUE, found {kv:?}"))?;
                pairs.push((
                    Key::parse(k).ok_or_else(|| format!("unknown key {k:?}"))?,
                    number(v)?,
                ));
            }
            if pairs.is_empty() {
                return Err("expect needs at least one KEY=VALUE".into());
            }
            Op::Expect(pairs)
        }
        "fail" => {
            arity(2)?;
            Op::Fail(number(tokens[1])?)
        }
        "worker" => {
            arity(2)?;
            Op::Worker(name(1)?)
        }
        "exit" => {
            arity(2)?;
            Op::Exit(name(1)?)
        }
        "same" | "differ" => {
            arity(3)?;
            let (a, b) = (name(1)?, name(2)?);
            if tokens[0] == "same" {
                Op::Same(a, b)
            } else {
                Op::Differ(a, b)
            }
        }
        "moved" | "stayed" => {
            arity(2)?;
            if tokens[0] == "moved" {
                Op::Moved(name(1)?)
            } else {
                Op::Stayed(name(1)?)
            }
        }
        other => return Err(format!("unknown step {other:?}")),
    })
}

pub fn parse(text: &str) -> Result<Scenario, String> {
    let mut policy_found = None;
    let mut steps = Vec::new();
    for (i, raw) in text.lines().enumerate() {
        let line = i + 1;
        let content = raw.split('#').next().unwrap_or("");
        let tokens: Vec<&str> = content.split_whitespace().collect();
        if tokens.is_empty() {
            continue;
        }
        let at = |e: String| format!("line {line}: {e}");
        if tokens[0] == "policy" {
            if policy_found.is_some() || !steps.is_empty() {
                return Err(at("policy must be the first step, once".into()));
            }
            policy_found = Some(policy(&tokens[1..]).map_err(at)?);
            continue;
        }
        if policy_found.is_none() {
            return Err(at("policy must be the first step".into()));
        }
        let (target, rest) = match tokens[0] {
            "pool" => (Target::Pool, &tokens[1..]),
            "on" if tokens.len() > 2 => (Target::Worker(tokens[1].to_string()), &tokens[2..]),
            _ => (Target::Main, &tokens[..]),
        };
        if rest.is_empty() {
            return Err(at("missing operation".into()));
        }
        let op = op(rest).map_err(at)?;
        let allowed = match (&target, &op) {
            (Target::Main, _) => true,
            (Target::Pool, Op::Alloc { .. } | Op::Free { .. } | Op::Realloc { .. }) => true,
            (
                Target::Worker(_),
                Op::Alloc { .. } | Op::Free { .. } | Op::Realloc { .. } | Op::Trim,
            ) => true,
            (Target::Worker(_), Op::Expect(keys)) => keys.iter().all(|(k, _)| !k.is_backing()),
            _ => false,
        };
        if !allowed {
            return Err(at(format!("{op:?} is not available for {target:?}")));
        }
        steps.push(Step { line, target, op });
    }
    let policy = policy_found.ok_or("missing policy")?;
    Ok(Scenario { policy, steps })
}

#[cfg(test)]
mod tests {
    use super::{Key, Op, Target, parse};

    #[test]
    fn parses_targets_options_and_comments() {
        let s = parse("policy quarter64 blocks=2\non w alloc a 64 align=8 fails # c\npool free a\nexpect hits=1\n").unwrap();
        assert_eq!(s.policy.blocks_per_class, 2);
        assert_eq!(s.steps[0].target, Target::Worker("w".into()));
        assert_eq!(
            s.steps[0].op,
            Op::Alloc {
                name: "a".into(),
                size: 64,
                align: 8,
                fails: true
            }
        );
        assert_eq!(s.steps[1].target, Target::Pool);
        assert_eq!(s.steps[2].op, Op::Expect(vec![(Key::Hits, 1)]));
    }

    #[test]
    fn rejects_malformed_steps() {
        for bad in [
            "alloc a 1\n",
            "policy nope\n",
            "policy native\npolicy native\n",
            "policy native\nalloc a 0\n",
            "policy native\nalloc a 8 align=3\n",
            "policy native\nexpect bogus=1\n",
            "policy native\npool trim\n",
            "policy native\non w expect backing_allocs=1\n",
            "policy native\nfree\n",
            "policy native\nwiggle\n",
        ] {
            assert!(parse(bad).is_err(), "{bad:?}");
        }
    }
}
