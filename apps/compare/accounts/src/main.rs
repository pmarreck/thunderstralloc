//! Build an in-memory B-tree and run concurrent balance queries against
//! one committed snapshot. Every reader returns a count and a sum.
#![forbid(unsafe_code)]

use redb::backends::InMemoryBackend;
use redb::{Database, ReadableDatabase, TableDefinition};
use std::thread;

const ACCOUNTS: TableDefinition<u64, u64> = TableDefinition::new("balances");
const ROWS: u64 = 100_000;

fn populate() -> Database {
    let db = Database::builder()
        .create_with_backend(InMemoryBackend::new())
        .unwrap();
    let transaction = db.begin_write().unwrap();
    {
        let mut table = transaction.open_table(ACCOUNTS).unwrap();
        for key in 0..ROWS {
            table.insert(key, (key * 79 + 11) % 1_000_003).unwrap();
        }
    }
    transaction.commit().unwrap();
    db
}

fn query(db: &Database, worker: u64, width: u64) -> (u64, u64) {
    let mut count = 0;
    let mut sum = 0;
    for batch in 0..256 {
        let transaction = db.begin_read().unwrap();
        let table = transaction.open_table(ACCOUNTS).unwrap();
        for slot in 0..64 {
            let index = (batch * 64 + slot) * 8 + worker;
            let first = (index * 104729) % (ROWS + 1 - width);
            if width == 1 {
                sum += table.get(first).unwrap().unwrap().value();
                count += 1;
            } else {
                for row in table.range(first..first + width).unwrap() {
                    let (_, balance) = row.unwrap();
                    sum += balance.value();
                    count += 1;
                }
            }
        }
    }
    (count, sum)
}

fn main() {
    let width = match std::env::args().nth(1).as_deref() {
        Some("point") => 1,
        Some("range16") => 16,
        Some("range") => 32,
        Some("range64") => 64,
        _ => panic!("usage: accounts point|range16|range|range64"),
    };
    let db = populate();
    let db = &db;
    thread::scope(|scope| {
        let tasks: Vec<_> = (0..8)
            .map(|id| scope.spawn(move || query(db, id, width)))
            .collect();
        for task in tasks {
            let (count, sum) = task.join().unwrap();
            println!("{count} {sum}");
        }
    });
}

#[test]
fn balances_match_the_direct_sum() {
    let db = populate();
    for width in [1, 16, 32, 64] {
        let mut expected = 0;
        for i in (0..131072).step_by(8) {
            let key = i * 104729 % (100001 - width);
            for offset in 0..width {
                expected += ((key + offset) * 79 + 11) % 1_000_003;
            }
        }
        assert_eq!(query(&db, 0, width), (16384 * width, expected));
    }
}
