use std::{fmt, io};

pub type Result<T> = std::result::Result<T, Error>;

/// The CLI distinguishes invalid arguments (64), blocked infrastructure (2)
/// and e.g. a guest command's exact exit code. Keep guest stdout separate.
#[derive(Debug)]
pub struct Error {
    pub code: i32,
    pub message: String,
    pub stdout: Vec<u8>,
}

impl Error {
    pub fn new(code: i32, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            stdout: Vec::new(),
        }
    }

    pub fn usage(message: impl Into<String>) -> Self {
        Self::new(64, message)
    }

    pub fn blocked(message: impl Into<String>) -> Self {
        Self::new(2, message)
    }

    pub fn failed(message: impl Into<String>) -> Self {
        Self::new(1, message)
    }

    pub fn with_stdout(mut self, data: Vec<u8>) -> Self {
        self.stdout = data;
        self
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(error: io::Error) -> Self {
        Self::blocked(error.to_string())
    }
}

impl From<serde_json::Error> for Error {
    fn from(error: serde_json::Error) -> Self {
        Self::blocked(format!("invalid JSON: {error}"))
    }
}
