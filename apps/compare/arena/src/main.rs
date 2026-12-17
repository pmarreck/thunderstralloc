//! Headless tower defense. Independent lanes of invaders take seeded
//! routes past a row of towers. A round ends when the last wave clears.
#![forbid(unsafe_code)]

use std::collections::VecDeque;
use std::thread;

struct Random(u64);

impl Random {
    fn draw(&mut self, range: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % range as u64) as usize
    }
}

struct Invader {
    health: u8,
    route: VecDeque<u8>,
}

impl Invader {
    fn spawn(random: &mut Random, length: usize) -> Self {
        let mut lane = random.draw(16);
        let route = (0..length)
            .map(|_| {
                lane = (lane + 15 + random.draw(3)) % 16;
                lane as u8
            })
            .collect();
        Self {
            health: 1 + random.draw(4) as u8,
            route,
        }
    }
}

#[derive(Default, Debug, PartialEq)]
struct Score {
    spawned: usize,
    defeated: usize,
    escaped: usize,
    damage: usize,
}

fn battle(seed: u64, waves: usize, width: usize) -> Score {
    let mut random = Random(seed);
    let mut invaders = VecDeque::new();
    let mut score = Score::default();
    let mut tick = 0;
    while tick < waves || !invaders.is_empty() {
        if tick < waves {
            // Vary the level's route length and the size of each squad.
            let length = width + random.draw(width);
            for _ in 0..1 + random.draw(12) {
                invaders.push_back(Invader::spawn(&mut random, length));
                score.spawned += 1;
            }
        }
        // Each charged tower fires at the oldest invader in its lane.
        let mut charged = if tick % 2 == 0 { 0x5555u16 } else { 0xaaaau16 };
        invaders.retain_mut(|invader| {
            let tower = 1 << invader.route.pop_front().unwrap();
            if tower & charged != 0 {
                charged &= !tower;
                score.damage += 1;
                invader.health -= 1;
            }
            if invader.health == 0 {
                score.defeated += 1;
                false
            } else if invader.route.is_empty() {
                score.escaped += 1;
                false
            } else {
                true
            }
        });
        tick += 1;
    }
    assert_eq!(score.spawned, score.defeated + score.escaped);
    score
}

fn main() {
    let (seed, width) = match std::env::args().nth(1).as_deref() {
        Some("short") => (107, 11),
        Some("long") => (619, 31),
        _ => panic!("usage: arena short|long"),
    };
    let games: Vec<_> = (0..8)
        .map(|id| thread::spawn(move || battle(seed + id, 60000, width)))
        .collect();
    for game in games {
        println!("{:?}", game.join().unwrap());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_board_drains_and_seed_controls_outcomes() {
        assert_eq!(battle(17, 0, 10), Score::default());
        let score = battle(107, 128, 11);
        assert_eq!(score, battle(107, 128, 11));
        assert_ne!(score, battle(619, 128, 11));
        assert!(score.defeated > 0 && score.escaped > 0);
        assert!(score.damage >= score.defeated);
        assert!(score.damage <= 4 * score.spawned);
    }
}
