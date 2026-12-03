//! Детокенизатор головы и вектор языка (порт `Tokenizer.swift` и `LanguageVector.swift`).

use crate::Error;

/// Для SentencePiece-словарей повторяет `SentencePieceProcessor.decode`:
/// `▁` превращается в пробел, ведущий пробел убирается, токены `<0xNN>` собираются в байты UTF-8.
pub struct Tokenizer {
    pub vocab: Vec<String>,
    pub sentencepiece: bool,
}

impl Tokenizer {
    pub fn piece(&self, id: usize) -> &str {
        self.vocab.get(id).map(String::as_str).unwrap_or("")
    }

    pub fn decode(&self, ids: &[usize]) -> String {
        if !self.sentencepiece {
            return ids.iter().map(|&i| self.piece(i)).collect();
        }
        let mut bytes: Vec<u8> = Vec::new();
        for &id in ids {
            let p = self.piece(id);
            if let Some(b) = byte_value(p) {
                bytes.push(b);
            } else if matches!(p, "<unk>" | "<s>" | "</s>" | "<pad>") {
                continue;
            } else {
                bytes.extend_from_slice(p.replace('▁', " ").as_bytes());
            }
        }
        let text = String::from_utf8_lossy(&bytes).into_owned();
        match text.strip_prefix(' ') {
            Some(rest) => rest.to_string(),
            None => text,
        }
    }
}

fn byte_value(p: &str) -> Option<u8> {
    if p.chars().count() == 6 && p.starts_with("<0x") && p.ends_with('>') {
        u8::from_str_radix(&p[3..5], 16).ok()
    } else {
        None
    }
}

/// Порт `gigaam.language.LanguageEmbedding._vector`: слот 0 это `auto`, слоты 1...N языки модели.
/// Тег `kk-ru` даёт смесь, вектор нормируется на сумму. `kz` маппится в `kk`.
pub fn language_vector(languages: &[String], slots: usize, tag: &str) -> Result<Vec<f32>, Error> {
    let mut v = vec![0f32; slots];
    for part in tag.split('-') {
        let mut code = part.trim().to_lowercase();
        if code == "kz" {
            code = "kk".into();
        }
        let index = if code == "auto" {
            Some(0)
        } else {
            languages.iter().position(|l| *l == code).map(|i| i + 1)
        };
        match index {
            Some(i) if i < slots => v[i] += 1.0,
            _ => return Err(Error::Model(format!("Неизвестный язык: {code}"))),
        }
    }
    let sum: f32 = v.iter().sum();
    if sum <= 0.0 {
        return Err(Error::Model(format!("Неизвестный язык: {tag}")));
    }
    Ok(v.into_iter().map(|x| x / sum).collect())
}
