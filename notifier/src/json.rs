//! App and notifier are updated separately. What one side does not know yet is skipped, so that the rest still counts.

use crate::keys::from_base64_standard;
use serde::Serialize;
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};

/// With sorted keys, because that is how `serde_json` keeps its objects.
pub fn sorted(content: &impl Serialize) -> Vec<u8> {
    let value = serde_json::to_value(content).expect("only names as keys");
    serde_json::to_vec(&value).expect("writing to memory")
}

/// Swift also takes 5.0 for a whole number.
pub fn whole(v: &Value) -> Option<i64> {
    v.as_i64().or_else(|| v.as_f64().filter(|n| n.fract() == 0.0 && n.abs() < 9e15).map(|n| n as i64))
}
pub fn bytes32(v: &Value) -> Option<[u8; 32]> {
    from_base64_standard(v.as_str()?)?.try_into().ok()
}
pub fn text(v: &Value) -> Option<String> {
    v.as_str().map(str::to_owned)
}

/// Only the entries this version understands. Missing or something else entirely: none.
pub fn entries<T, C: FromIterator<T>>(v: &Value, read: impl Fn(&Value) -> Option<T>) -> C {
    v.as_array().into_iter().flatten().filter_map(read).collect()
}
pub fn named<T>(v: &Value, read: impl Fn(&Value) -> Option<T>) -> BTreeMap<String, T> {
    v.as_object().into_iter().flatten().filter_map(|(k, v)| Some((k.clone(), read(v)?))).collect()
}

/// Is everything from `original` still there after reading it and writing it `again`? The order does not matter, additions neither.
pub fn loses_nothing(original: &Value, again: &Value) -> bool {
    match (original, again) {
        (Value::Null, _) => true,
        (Value::Object(a), Value::Object(b)) => a.iter().all(|(k, v)| loses_nothing(v, b.get(k).unwrap_or(&Value::Null))),
        (Value::Array(a), Value::Array(b)) => {
            // Lists of names can be long.
            let names: Option<HashSet<&str>> = b.iter().map(Value::as_str).collect();
            match names {
                Some(names) if a.iter().all(Value::is_string) => a.iter().all(|n| n.as_str().is_some_and(|n| names.contains(n))),
                _ => a.iter().all(|x| b.iter().any(|y| loses_nothing(x, y))),
            }
        }
        (Value::Number(a), Value::Number(b)) => a == b || a.as_f64() == b.as_f64(),
        (a, b) => a == b,
    }
}

/// For answers from Gitea, where anything else than expected makes the whole answer unreadable. Swift does it the same way.
pub mod strict {
    use crate::date::Date;
    use serde::{Deserialize, Deserializer, de::Error};
    use serde_json::Value;

    pub fn whole<'de, D: Deserializer<'de>>(d: D) -> Result<i64, D::Error> {
        super::whole(&Value::deserialize(d)?).ok_or_else(|| D::Error::custom("not a whole number"))
    }
    pub fn maybe_whole<'de, D: Deserializer<'de>>(d: D) -> Result<Option<i64>, D::Error> {
        let v = Value::deserialize(d)?;
        if v.is_null() { Ok(None) } else { super::whole(&v).map(Some).ok_or_else(|| D::Error::custom("not a whole number")) }
    }
    pub fn time<'de, D: Deserializer<'de>>(d: D) -> Result<Date, D::Error> {
        Date::read(&String::deserialize(d)?).ok_or_else(|| D::Error::custom("not a time"))
    }
    pub fn maybe_time<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Date>, D::Error> {
        Option::<String>::deserialize(d)?.map(|t| Date::read(&t).ok_or_else(|| D::Error::custom("not a time"))).transpose()
    }
    pub fn address<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
        Some(String::deserialize(d)?).filter(|a| !a.is_empty()).ok_or_else(|| D::Error::custom("not an address"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The same as `LosesNothingTests` in Swift.
    #[test]
    fn compares() {
        for (original, again, same) in [
            (json!({"a": 1, "b": [1, 2]}), json!({"b": [2, 1], "a": 1, "c": 0}), true),
            (json!({"a": null}), json!({}), true),
            (json!({"a": true}), json!({"a": true}), true),
            (json!({"a": 1}), json!({"a": 2}), false),
            (json!({"a": {"b": "x"}}), json!({"a": {}}), false),
            (json!({"a": ["x", "y"]}), json!({"a": ["x"]}), false),
            (json!({"a": ["x", "y"]}), json!({"a": ["y", "x", "z"]}), true),
            (json!({"a": "1"}), json!({"a": 1}), false),
            (json!({"a": []}), json!({"a": {}}), false),
            (json!({"a": []}), json!({}), false),
            (json!({"a": 5}), json!({"a": 5.0}), true),
        ] {
            assert_eq!(loses_nothing(&original, &again), same, "{original} {again}");
        }
    }

    #[test]
    fn whole_numbers() {
        assert_eq!([json!(5), json!(5.0), json!(5.5), json!("5"), json!(true), json!(1e300)].map(|v| whole(&v)), [Some(5), Some(5), None, None, None, None]);
    }
}
