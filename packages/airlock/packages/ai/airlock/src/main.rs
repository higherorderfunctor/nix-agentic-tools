mod cli;

use std::{error::Error, process::ExitCode};

use airlock::{ca, server};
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
        Command::Serve { listen } => Ok(server::run(listen)?),
        Command::Ca {
            command: CaCommand::Init { instance },
        } => {
            let base = ca::RuntimeBase::from_environment()?;
            println!("{}", ca::init(&base, &instance)?.display());
            Ok(())
        }
    }
}
