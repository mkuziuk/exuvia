//! Do not let two parsers choose different owners, destinations or recording
//! policies from an ambiguous record. serde_json::Value alone keeps the last
//! occurrence of a repeated key, including inside nested adapter metadata.
use serde::{
    Deserialize, Deserializer,
    de::{Error, MapAccess, SeqAccess, Visitor},
};
use serde_json::{Map, Value};
use std::fmt;

pub fn parse(input: &[u8]) -> serde_json::Result<Value> {
    serde_json::from_slice::<Unique>(input).map(|value| value.0)
}

struct Unique(Value);

impl<'de> Deserialize<'de> for Unique {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        d.deserialize_any(Json)
    }
}

struct Json;

impl<'de> Visitor<'de> for Json {
    type Value = Unique;

    fn expecting(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str("JSON without duplicate keys")
    }

    fn visit_map<M: MapAccess<'de>>(self, mut source: M) -> Result<Unique, M::Error> {
        let mut object = Map::new();
        while let Some(key) = source.next_key::<String>()? {
            if object.contains_key(&key) {
                return Err(M::Error::custom("duplicate object key"));
            }
            object.insert(key, source.next_value::<Unique>()?.0);
        }
        Ok(Unique(Value::Object(object)))
    }

    fn visit_seq<S: SeqAccess<'de>>(self, mut source: S) -> Result<Unique, S::Error> {
        let mut items = Vec::new();
        while let Some(item) = source.next_element::<Unique>()? {
            items.push(item.0);
        }
        Ok(Unique(Value::Array(items)))
    }

    fn visit_unit<E>(self) -> Result<Unique, E> {
        Ok(Unique(Value::Null))
    }

    fn visit_bool<E>(self, value: bool) -> Result<Unique, E> {
        Ok(Unique(value.into()))
    }

    fn visit_str<E>(self, value: &str) -> Result<Unique, E> {
        Ok(Unique(value.into()))
    }

    fn visit_i64<E>(self, value: i64) -> Result<Unique, E> {
        Ok(Unique(value.into()))
    }

    fn visit_u64<E>(self, value: u64) -> Result<Unique, E> {
        Ok(Unique(value.into()))
    }

    fn visit_f64<E>(self, value: f64) -> Result<Unique, E> {
        Ok(Unique(value.into()))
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
        }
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
