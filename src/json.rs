//! Do not let two parsers choose different owners, destinations or recording
//! policies from an ambiguous record. serde_json::Value alone keeps the last
//! occurrence of a repeated key, including inside nested adapter metadata.
use serde::{
    Deserializer,
    de::{DeserializeOwned, DeserializeSeed, Error, MapAccess, SeqAccess, Visitor},
};
use serde_json::{Map, Value};
use std::fmt;

pub fn parse(input: &[u8]) -> serde_json::Result<Value> {
    parse_document(input, 127)
}

/// Derived Serde structs also accept positional arrays. Inventories and
/// receipts must identify each field by name, independent of Rust field order.
pub fn object<T: DeserializeOwned>(record: &Value) -> Option<T> {
    record.as_object()?;
    T::deserialize(record).ok()
}

pub fn objects<T: DeserializeOwned>(list: &Value) -> Option<Vec<T>> {
    list.as_array()?.iter().map(object).collect()
}

pub fn parse_object<T: DeserializeOwned>(input: impl AsRef<[u8]>) -> Option<T> {
    let value = parse(input.as_ref()).ok()?;
    value.as_object()?;
    serde_json::from_value(value).ok()
}

/// Windows UI Automation uses an object and a children array per group.
/// Real desktop trees can exceed serde_json's default 127-container limit.
/// The UI visitor still enforces a finite budget on every branch.
pub fn parse_ui(input: &[u8]) -> serde_json::Result<Value> {
    parse_document(input, UI_DEPTH)
}

const UI_DEPTH: u16 = 256;

/// The normalized envelope can be deeper than its validated driver inputs.
/// Reuse its in-memory tree only if it passes the same limit as the wire format.
pub fn fits_ui(value: &Value) -> bool {
    fn fits(value: &Value, remaining: u16) -> bool {
        match value {
            Value::Object(map) => remaining > 0 && map.values().all(|v| fits(v, remaining - 1)),
            Value::Array(items) => remaining > 0 && items.iter().all(|v| fits(v, remaining - 1)),
            _ => true,
        }
    }
    fits(value, UI_DEPTH)
}

fn parse_document(input: &[u8], depth: u16) -> serde_json::Result<Value> {
    let mut parser = serde_json::Deserializer::from_slice(input);
    if depth > 127 {
        parser.disable_recursion_limit();
    }
    let value = Json(depth).deserialize(&mut parser)?;
    parser.end()?;
    Ok(value)
}

#[derive(Clone, Copy)]
struct Json(u16);

impl Json {
    fn child<E: Error>(self) -> Result<Self, E> {
        self.0
            .checked_sub(1)
            .map(Self)
            .ok_or_else(|| E::custom("JSON nesting limit exceeded"))
    }
}

impl<'de> DeserializeSeed<'de> for Json {
    type Value = Value;

    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Value, D::Error> {
        d.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for Json {
    type Value = Value;

    fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str("JSON without duplicate keys")
    }

    fn visit_map<M: MapAccess<'de>>(self, mut source: M) -> Result<Value, M::Error> {
        let child = self.child()?;
        let mut object = Map::new();
        while let Some(key) = source.next_key::<String>()? {
            let serde_json::map::Entry::Vacant(slot) = object.entry(key) else {
                return Err(M::Error::custom("duplicate object key"));
            };
            slot.insert(source.next_value_seed(child)?);
        }
        Ok(Value::Object(object))
    }

    fn visit_seq<S: SeqAccess<'de>>(self, mut source: S) -> Result<Value, S::Error> {
        let child = self.child()?;
        let mut items = Vec::new();
        while let Some(item) = source.next_element_seed(child)? {
            items.push(item);
        }
        Ok(Value::Array(items))
    }

    fn visit_unit<E>(self) -> Result<Value, E> {
        Ok(Value::Null)
    }

    fn visit_bool<E>(self, value: bool) -> Result<Value, E> {
        Ok(value.into())
    }

    fn visit_str<E>(self, value: &str) -> Result<Value, E> {
        Ok(value.into())
    }

    fn visit_i64<E>(self, value: i64) -> Result<Value, E> {
        Ok(value.into())
    }

    fn visit_u64<E>(self, value: u64) -> Result<Value, E> {
        Ok(value.into())
    }

    fn visit_f64<E>(self, value: f64) -> Result<Value, E> {
        Ok(value.into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ambiguous_records_and_concatenated_documents_fail() {
        for input in [
            r#"{"platform":"windows","platform":"macos"}"#,
            r#"{"linux":{"host":"local","h\u006fst":"remote"}}"#,
            r#"{"video":[{"status":"saved","status":"failed"}]}"#,
            r#"{"status":"deleted"} {"status":"running"}"#,
        ] {
            assert!(parse(input.as_bytes()).is_err());
            assert!(parse_ui(input.as_bytes()).is_err());
        }
    }

    #[test]
    fn deep_ui_documents_are_bounded_and_still_reject_duplicate_keys() {
        let nested = |n: usize, item: &str| format!("{}{item}{}", "[".repeat(n), "]".repeat(n));
        assert!(parse(nested(127, "1").as_bytes()).is_ok());
        assert!(parse(nested(128, "1").as_bytes()).is_err());
        let deepest = parse_ui(nested(256, "1").as_bytes()).unwrap();
        assert!(fits_ui(&deepest));
        assert!(!fits_ui(&Value::Array(vec![deepest])));
        assert!(parse_ui(nested(257, "1").as_bytes()).is_err());
        assert!(parse_ui(nested(140, r#"{"id":1,"\u0069d":2}"#).as_bytes()).is_err());
        let excessive = format!("{}0{}", r#"{"key":"#.repeat(10_000), "}".repeat(10_000));
        assert!(parse_ui(excessive.as_bytes()).is_err());
    }

    #[test]
    fn round_trips_unknown_fields_without_coercion() {
        let data = br#"{"s":"\u01f0","a":[null,true,false,-17,2.50,18446744073709551615]}"#;
        assert_eq!(
            parse(data).unwrap(),
            serde_json::from_slice::<Value>(data).unwrap()
        );
    }
}
