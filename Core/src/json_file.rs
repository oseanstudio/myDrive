use std::io::{self, BufWriter, Write};

// serde_json emits many small writes, especially for arrays of file hashes.
// Report a failed final flush before the caller syncs and publishes the file.
pub(crate) fn write(out: impl Write, value: &impl serde::Serialize) -> io::Result<()> {
    let mut writer = BufWriter::with_capacity(64 * 1024, out);
    serde_json::to_writer(&mut writer, value)?;
    writer.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Default)]
    struct Sink {
        bytes: Vec<u8>,
        writes: usize,
        fail_flush: bool,
    }

    impl Write for Sink {
        fn write(&mut self, data: &[u8]) -> io::Result<usize> {
            self.writes += 1;
            self.bytes.write(data)
        }
        fn flush(&mut self) -> io::Result<()> {
            if self.fail_flush {
                return Err(io::Error::other("disk full"));
            }
            Ok(())
        }
    }

    #[test]
    fn batches_hashes_without_changing_json_and_propagates_flush_errors() {
        let hashes = vec![[123u8; 32]; 2500];
        let mut sink = Sink::default();
        write(&mut sink, &hashes).unwrap();
        assert_eq!(sink.bytes, serde_json::to_vec(&hashes).unwrap());
        assert!(sink.writes < 10, "{} writes", sink.writes);
        sink.fail_flush = true;
        assert!(write(&mut sink, &true).is_err());
    }
}
