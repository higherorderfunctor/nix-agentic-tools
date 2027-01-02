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
            let (listen, selection) = match config {
                Some(path) => {
                    let config = Config::read(&path)?;
                    (
                        (config.listen.host, config.listen.port).into(),
                        config.interception_policy(&path)?,
                    )
                }
                None => (listen, Default::default()),
            };
            Ok(server::run(listen, selection)?)
        }
        #[cfg(target_os = "linux")]
        Command::ServeTransparent { config: path } => {
            let config = Config::read_transparent(&path)?;
            let listen = (config.listen.host, config.listen.port).into();
            Ok(server::run_transparent(
                listen,
                config.interception_policy(&path)?,
            )?)
        }
        Command::Ca { command } => {
            let base = ca::RuntimeBase::from_environment()?;
            let path = match command {
                CaCommand::Check(args) => ca::Authority::open(&base, &args.instance)?
                    .certificate_path()
                    .to_owned(),
                CaCommand::Init {
                    args,
                    create_home_under,
                } => {
                    if let Some(parent) = create_home_under {
                        base.provision_home(&parent)?;
                    }
                    ca::init(&base, &args.instance)?
                }
            };
            let mut stdout = io::stdout().lock();
            stdout.write_all(path.as_os_str().as_bytes())?;
            stdout.write_all(b"\n")?;
            Ok(())
        }
    }
}
