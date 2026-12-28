// SPDX-License-Identifier: GPL-3.0-or-later
//! Persistent, offline CLI. Arguments: model directory, thread count, then
//! "pack.tzf:code,code" entries in preference order (or --inspect and filenames).
//! Each request: "language samples beam timestamps promptBytes\n", UTF-8 prompt,
//! then mono f32le at 16 kHz. Responses: progress bytes 1..99, then 100 (success)
//! or 101 (fatal error), u32le byte count and UTF-8 "language\ntext" or error.
use std::{
    env, fs,
    io::{self, BufRead, Read, Write},
    path::Path,
};
use tinyasr::{Event, Models, Options, Session, Transcription, Word, lid};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn load(pack: &str, threads: usize) -> Result<Models> {
    let mut m = Models::load_file(pack, "silero_vad.onnx")?;
    m.set_threads(threads);
    m.set_para_file(Some(Path::new("tinypar.tpar")))?;
    Ok(m)
}

fn send(status: u8, text: &str) -> Result<()> {
    let mut out = io::stdout().lock();
    out.write_all(&[status])?;
    out.write_all(&u32::try_from(text.len())?.to_le_bytes())?;
    out.write_all(text.as_bytes())?;
    out.flush()?;
    Ok(())
}

fn append(text: &mut String, words: &[Word], timestamps: bool) {
    if let (true, Some(first), Some(last)) = (timestamps, words.first(), words.last()) {
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str(&format!("[{:.1}->{:.1}] ", first.start, last.end));
    }
    for word in words {
        if !word.join && !text.is_empty() && !text.ends_with(char::is_whitespace) {
            text.push(' ');
        }
        text.push_str(&word.text);
    }
}

fn read_pcm(input: &mut dyn Read, n: usize) -> Result<Vec<f32>> {
    let mut bytes = vec![0; n * 4];
    input.read_exact(&mut bytes)?;
    Ok(bytes
        .chunks_exact(4)
        .map(|b| f32::from_le_bytes(b.try_into().unwrap()).clamp(-1., 1.))
        .collect())
}

// Live requests replace the sample count with "preview" or "typing".
// Each u32le-sized block (zero = finish) gets exactly one framed reply:
// language, newly committed text and current provisional text, separated by NUL.
// The final reply contains the complete transcript instead of a delta.
fn live(
    input: &mut impl Read,
    routes: &[(&str, &str)],
    lid: &lid::Model,
    threads: usize,
    header: &[&str],
    prompt: &str,
) -> Result<()> {
    let mut language = header[0].to_owned();
    let mut first = Vec::new();
    let mut finished = false;
    let read_block = |input: &mut dyn Read| -> Result<Vec<f32>> {
        let mut size = [0; 4];
        input.read_exact(&mut size)?;
        let n = u32::from_le_bytes(size) as usize;
        if n > 16000 * 10 {
            return Err("oversized live block".into());
        }
        read_pcm(input, n)
    };
    if language == "auto" {
        let candidates: Vec<_> = routes.iter().map(|r| r.0).collect();
        loop {
            let block = read_block(input)?;
            finished = block.is_empty();
            first.extend(block);
            if finished || first.len() >= 32000 {
                if let Some((code, _)) = lid.detect(&first, &candidates) {
                    language = code;
                    break;
                }
                // Retain a short overlap for speech starting at the boundary.
                first.drain(..first.len().saturating_sub(4000));
            }
            send(100, "auto\0\0")?;
            if finished {
                return Ok(());
            }
        }
    }
    let file = routes
        .iter()
        .find(|r| r.0 == language)
        .ok_or("Language not installed")?
        .1;
    let model = load(file, threads)?;
    let opts = Options {
        beam: header[2].parse()?,
        ..Default::default()
    };
    let mut session = Session::new(&model, &language, opts)?;
    session.set_context(&[(prompt, 1.0)], 0.0);
    let timestamps = header[3] == "1";
    let mut text = String::new();
    let mut partial = String::new();
    loop {
        let block = if !first.is_empty() {
            std::mem::take(&mut first)
        } else {
            let block = read_block(input)?;
            finished = block.is_empty();
            block
        };
        let before = text.len();
        let mut events = session.push(&block);
        if finished {
            events.extend(session.finish());
        }
        for event in events {
            match event {
                Event::Commit(words) => {
                    append(&mut text, &words, timestamps);
                    partial.clear();
                }
                Event::Partial { open, tail } => {
                    partial.clear();
                    append(&mut partial, &open, false);
                    append(&mut partial, &tail, false);
                }
                // Reformatting text already inserted into an editor would undo user edits.
                Event::Replace(words) if header[1] == "preview" && !timestamps => {
                    text.clear();
                    append(&mut text, &words, false);
                }
                _ => {}
            }
        }
        let delta = if finished { &text } else { &text[before..] };
        send(100, &format!("{language}\0{delta}\0{partial}"))?;
        if finished {
            return Ok(());
        }
    }
}

fn run() -> Result<()> {
    let mut args = env::args().skip(1);
    env::set_current_dir(args.next().ok_or("missing directory")?)?;
    let threads = args
        .next()
        .ok_or("missing CPU count")?
        .parse::<usize>()?
        .clamp(1, 16);
    let mut lid = lid::Model::from_file("tinylid.bin")?;
    lid.set_vad(&fs::read("silero_vad.onnx")?)?;
    lid.set_threads(threads);
    let packs: Vec<_> = args.collect();
    if packs.first().map(String::as_str) == Some("--inspect") {
        for file in &packs[1..] {
            println!("{}:{}", file, load(file, threads)?.langs().join(","));
        }
        return Ok(());
    }
    let mut routes = Vec::new();
    for spec in &packs {
        let (file, langs) = spec.split_once(':').ok_or("missing language list")?;
        routes.extend(langs.split(',').map(|code| (code, file)));
    }
    let candidates: Vec<_> = routes.iter().map(|r| r.0).collect();
    if candidates.is_empty() {
        return Err("Download a language pack first.".into());
    }
    let mut cache: Option<(&str, Models)> = None;
    send(100, "ready")?;
    let mut input = io::stdin().lock();
    loop {
        let mut line = String::new();
        if input.read_line(&mut line)? == 0 {
            return Ok(());
        }
        let fields: Vec<_> = line.split_whitespace().collect();
        let [lang, samples, beam, times, size] = fields.as_slice() else {
            return Err("bad request".into());
        };
        let mut prompt = vec![0; size.parse()?];
        input.read_exact(&mut prompt)?;
        if matches!(*samples, "typing" | "preview") {
            return live(
                &mut input,
                &routes,
                &lid,
                threads,
                &fields,
                std::str::from_utf8(&prompt)?,
            );
        }
        let total: usize = samples.parse()?;
        let mut remaining = total;
        let mut pcm = Vec::new();
        let mut language = lang.to_string();
        // Skip silent windows, including long intros, without buffering the whole file.
        while language == "auto" && remaining > 0 {
            pcm = read_pcm(&mut input, remaining.min(60 * 16000))?;
            remaining -= pcm.len();
            if let Some((code, _)) = lid.detect(&pcm, &candidates) {
                language = code;
            }
        }
        if language == "auto" {
            send(100, "auto\n")?;
            continue;
        }
        let file = routes
            .iter()
            .find(|r| r.0 == language)
            .ok_or("Language not installed")?
            .1;
        if cache.as_ref().map(|c| c.0) != Some(file) {
            cache = Some((file, load(file, threads)?));
        }
        let mut decoder = Transcription::new(&cache.as_ref().unwrap().1, &language, beam.parse()?)?;
        decoder.set_context(&[(std::str::from_utf8(&prompt)?, 1.0)], 0.0);
        let mut text = String::new();
        let mut progress = 0;
        loop {
            decoder.push(&pcm);
            if remaining == 0 {
                decoder.finish();
            }
            for words in decoder.by_ref() {
                append(&mut text, &words, *times == "1");
            }
            if remaining == 0 {
                break;
            }
            // At most 99 bytes before the client finishes writing the audio.
            let percent = ((total - remaining) * 100 / total) as u8;
            if percent > progress {
                io::stdout().write_all(&[percent])?;
                io::stdout().flush()?;
                progress = percent;
            }
            pcm = read_pcm(&mut input, remaining.min(8 * 16000))?;
            remaining -= pcm.len();
        }
        send(100, &format!("{language}\n{}", text.trim()))?;
    }
}

fn main() {
    if let Err(e) = run() {
        let _ = send(101, &e.to_string());
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn spacing_across_pieces() {
        let mut text = String::new();
        for (s, join) in [
            ("Hello", false),
            ("world", false),
            ("!", true),
            ("\n", true),
            ("你好", false),
            ("。", true),
        ] {
            append(
                &mut text,
                &[Word {
                    text: s.into(),
                    start: 0.,
                    end: 1.,
                    join,
                }],
                false,
            );
        }
        assert_eq!(text, "Hello world!\n你好。");
    }
}
