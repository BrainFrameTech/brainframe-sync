// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The other end of a handshake, using snow, for tool/noise_interop.dart.
//!
//! Messages are lines of hex on standard input and output. After the
//! handshake, it decrypts each line and sends the content back, encrypted.
//!
//!   noise_interop call PRIVATE_KEY PROLOGUE REMOTE_PUBLIC_KEY
//!   noise_interop answer PRIVATE_KEY PROLOGUE

use std::error::Error;
use std::io::{stdin, stdout, BufRead, Write};

fn encode(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn decode(text: &str) -> Result<Vec<u8>, Box<dyn Error>> {
    (0..text.len())
        .step_by(2)
        .map(|i| {
            let pair = text.get(i..i + 2).ok_or("odd number of digits")?;
            Ok(u8::from_str_radix(pair, 16)?)
        })
        .collect()
}

fn send(bytes: &[u8]) -> std::io::Result<()> {
    let mut out = stdout().lock();
    writeln!(out, "{}", encode(bytes))?;
    out.flush()
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let private = decode(&args[1])?;
    let prologue = decode(&args[2])?;
    let mut lines = stdin().lock().lines();
    let mut receive = || -> Result<Vec<u8>, Box<dyn Error>> {
        decode(&lines.next().ok_or("input ended")??)
    };
    let mut buffer = vec![0u8; 65535];

    let builder = snow::Builder::new("Noise_IK_25519_ChaChaPoly_SHA256".parse()?)
        .local_private_key(&private)?
        .prologue(&prologue)?;
    let handshake = match args[0].as_str() {
        "call" => {
            let remote = decode(&args[3])?;
            let mut state = builder.remote_public_key(&remote)?.build_initiator()?;
            let length = state.write_message(&[], &mut buffer)?;
            send(&buffer[..length])?;
            state.read_message(&receive()?, &mut buffer)?;
            state
        }
        "answer" => {
            let mut state = builder.build_responder()?;
            state.read_message(&receive()?, &mut buffer)?;
            let length = state.write_message(&[], &mut buffer)?;
            send(&buffer[..length])?;
            state
        }
        other => return Err(format!("unknown role {other}").into()),
    };

    // Both ends compare these.
    send(handshake.get_handshake_hash())?;
    send(handshake.get_remote_static().ok_or("no remote key")?)?;

    let mut session = handshake.into_transport_mode()?;
    let mut content = vec![0u8; 65535];
    while let Ok(message) = receive() {
        let length = session.read_message(&message, &mut content)?;
        let length = session.write_message(&content[..length], &mut buffer)?;
        send(&buffer[..length])?;
    }
    Ok(())
}
