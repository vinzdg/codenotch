//! The reset card's sound: Windows' own notification beep, or one of Codenotch's seven, at a volume
//! of the user's choosing. The seven are compiled into the binary from ../media, so playing one reads
//! nothing from disk; it is decoded from memory on a thread of its own and the thread ends with it.

/// How many sounds of its own Codenotch carries, named "1" to "7" in the config.
pub const CUSTOM: usize = 7;
pub const DEFAULT: &str = "windows";
/// A custom sound never goes quieter than a quarter: below that it is too easily missed.
pub const MIN_VOLUME: u8 = 25;
pub const MAX_VOLUME: u8 = 100;

#[cfg(windows)]
static SOUNDS: [&[u8]; CUSTOM] = [
    include_bytes!("../../media/1.mp3"),
    include_bytes!("../../media/2.mp3"),
    include_bytes!("../../media/3.mp3"),
    include_bytes!("../../media/4.mp3"),
    include_bytes!("../../media/5.mp3"),
    include_bytes!("../../media/6.mp3"),
    include_bytes!("../../media/7.mp3"),
];

/// "1" to "7" → its index; anything else (the default "windows" included) is the Windows beep.
fn custom_index(sound: &str) -> Option<usize> {
    sound.parse::<usize>().ok().filter(|n| (1..=CUSTOM).contains(n)).map(|n| n - 1)
}

/// What the config may hold: "windows" or "1" to "7". Anything else reads as the default.
pub fn normalize(sound: &str) -> String {
    if custom_index(sound).is_some() { sound.to_string() } else { DEFAULT.to_string() }
}

pub fn clamp_volume(volume: u8) -> u8 {
    volume.clamp(MIN_VOLUME, MAX_VOLUME)
}

/// Plays without waiting. A newer sound cuts an older one short, so trying several in Settings
/// never stacks them up.
pub fn play(sound: &str, volume: u8) {
    match custom_index(sound) {
        Some(index) => play_custom(index, clamp_volume(volume)),
        None => beep(),
    }
}

#[cfg(windows)]
static TURN: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

#[cfg(windows)]
fn play_custom(index: usize, volume: u8) {
    use std::sync::atomic::Ordering;
    let turn = TURN.fetch_add(1, Ordering::SeqCst) + 1;
    std::thread::spawn(move || {
        // The output device is opened per sound and dropped with it: nothing stays open between alerts
        let Ok((_stream, handle)) = rodio::OutputStream::try_default() else { beep(); return };
        let Ok(sink) = rodio::Sink::try_new(&handle) else { beep(); return };
        let Ok(source) = rodio::Decoder::new(std::io::Cursor::new(SOUNDS[index])) else { beep(); return };
        sink.set_volume(volume as f32 / 100.0);
        sink.append(source);
        while !sink.empty() {
            if TURN.load(Ordering::SeqCst) != turn {
                sink.stop();
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(40));
        }
    });
}

#[cfg(not(windows))]
fn play_custom(_index: usize, _volume: u8) {}

#[cfg(windows)]
fn beep() {
    use windows::Win32::System::Diagnostics::Debug::MessageBeep;
    use windows::Win32::UI::WindowsAndMessaging::MB_ICONASTERISK;
    let _ = unsafe { MessageBeep(MB_ICONASTERISK) };
}

#[cfg(not(windows))]
fn beep() {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_seven_and_windows_are_sounds() {
        assert_eq!(normalize("windows"), "windows");
        assert_eq!(normalize("1"), "1");
        assert_eq!(normalize("7"), "7");
        assert_eq!(normalize("0"), "windows");
        assert_eq!(normalize("8"), "windows");
        assert_eq!(normalize("../x.mp3"), "windows");
    }

    #[test]
    fn volume_stays_between_a_quarter_and_full() {
        assert_eq!(clamp_volume(0), 25);
        assert_eq!(clamp_volume(60), 60);
        assert_eq!(clamp_volume(255), 100);
    }

    #[cfg(windows)]
    #[test]
    fn every_embedded_sound_decodes() {
        for (i, bytes) in SOUNDS.iter().enumerate() {
            assert!(rodio::Decoder::new(std::io::Cursor::new(*bytes)).is_ok(), "sound {}", i + 1);
        }
    }
}
