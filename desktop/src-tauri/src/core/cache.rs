use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Full cached translation payload preserving detected language and optional Youdao dictionary details.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CachedTranslation {
    pub translated_text: String,
    pub detected_source_language: Option<String>,
    pub dictionary_details: Option<String>,
}

struct Entry {
    value: CachedTranslation,
    expires_at: Instant,
    last_access: Instant,
}

/// Bounded in-memory LRU + TTL phrase cache with automatic expiry pruning.
pub struct PhraseCache {
    max_entries: usize,
    ttl: Duration,
    storage: Mutex<HashMap<String, Entry>>,
}

impl PhraseCache {
    pub fn new(max_entries: usize, ttl_seconds: u64) -> Self {
        Self {
            max_entries: max_entries.max(1),
            ttl: Duration::from_secs(ttl_seconds),
            storage: Mutex::new(HashMap::new()),
        }
    }

    pub fn get(&self, key: &str) -> Option<CachedTranslation> {
        self.get_at(key, Instant::now())
    }

    pub fn get_at(&self, key: &str, now: Instant) -> Option<CachedTranslation> {
        let mut map = self.storage.lock().unwrap();
        if let Some(entry) = map.get_mut(key) {
            if entry.expires_at <= now {
                map.remove(key);
                return None;
            }
            entry.last_access = now;
            return Some(entry.value.clone());
        }
        None
    }

    pub fn set(&self, key: String, value: CachedTranslation) {
        self.set_at(key, value, Instant::now());
    }

    pub fn set_at(&self, key: String, value: CachedTranslation, now: Instant) {
        let mut map = self.storage.lock().unwrap();
        map.insert(
            key,
            Entry {
                value,
                expires_at: now + self.ttl,
                last_access: now,
            },
        );
        if map.len() > self.max_entries {
            map.retain(|_, e| e.expires_at > now);
        }
        if map.len() > self.max_entries {
            let overflow = map.len() - self.max_entries;
            let mut keys_by_age: Vec<(String, Instant)> =
                map.iter().map(|(k, v)| (k.clone(), v.last_access)).collect();
            keys_by_age.sort_by_key(|(_, ts)| *ts);
            for (k, _) in keys_by_age.into_iter().take(overflow) {
                map.remove(&k);
            }
        }
    }

    pub fn clear(&self) {
        let mut map = self.storage.lock().unwrap();
        map.clear();
        map.shrink_to_fit();
    }

    pub fn len(&self) -> usize {
        self.storage.lock().unwrap().len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_preserves_metadata_and_respects_ttl_and_lru() {
        let cache = PhraseCache::new(2, 60);
        let t0 = Instant::now();

        cache.set_at(
            "k1".into(),
            CachedTranslation {
                translated_text: "发布".into(),
                detected_source_language: Some("en".into()),
                dictionary_details: Some("/rɪˈliːs/\nn. 发布".into()),
            },
            t0,
        );
        cache.set_at(
            "k2".into(),
            CachedTranslation {
                translated_text: "你好".into(),
                detected_source_language: Some("en".into()),
                dictionary_details: None,
            },
            t0 + Duration::from_secs(1),
        );

        // Touch k1 so k2 becomes oldest
        let hit1 = cache.get_at("k1", t0 + Duration::from_secs(2)).unwrap();
        assert_eq!(hit1.detected_source_language.as_deref(), Some("en"));
        assert_eq!(hit1.dictionary_details.as_deref(), Some("/rɪˈliːs/\nn. 发布"));

        // Insert k3 -> k2 evicted
        cache.set_at(
            "k3".into(),
            CachedTranslation {
                translated_text: "谢谢".into(),
                detected_source_language: None,
                dictionary_details: None,
            },
            t0 + Duration::from_secs(3),
        );
        assert!(cache.get_at("k1", t0 + Duration::from_secs(4)).is_some());
        assert!(cache.get_at("k2", t0 + Duration::from_secs(4)).is_none());
        assert!(cache.get_at("k3", t0 + Duration::from_secs(4)).is_some());

        // Expired after TTL
        assert!(cache.get_at("k1", t0 + Duration::from_secs(65)).is_none());
    }
}
