mod cli;

use std::{
    error::Error,
    io::{self, Write},
    os::unix::ffi::OsStrExt,
    process::ExitCode,
};

use airlock::{ca, config::Config, server};
use clap::Parser;
use cli::{CaCommand, Cli, Command};

fn main() -> ExitCode {
    match run(Cli::parse()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            // Messages leave their cause to the chain, so print each link once.
            let mut message = error.to_string();
            let mut cause = error.source();
            while let Some(link) = cause {
                message.push_str(&format!(": {link}"));
                cause = link.source();
            }
            eprintln!("airlock: {message}");
            ExitCode::FAILURE
        }
    }
}

fn run(cli: Cli) -> Result<(), Box<dyn Error>> {
    match cli.command {
        Command::Serve { listen, config } => {
            let listen = match config {
                Some(path) => {
                    let listen = Config::read(&path)?.listen;
                    (listen.host, listen.port).into()
                }
                None => listen,
            };
            Ok(server::run(listen)?)
        }
        Command::Ca { command } => {
            let base = ca::RuntimeBase::from_environment()?;
            let path = match command {
                CaCommand::Check(args) => ca::Authority::open(&base, &args.instance)?
                    .certificate_path()
                    .to_owned(),
                CaCommand::Init(args) => ca::init(&base, &args.instance)?,
            };
            let mut stdout = io::stdout().lock();
            stdout.write_all(path.as_os_str().as_bytes())?;
            stdout.write_all(b"\n")?;
            Ok(())
        }
    }
}
