use std::{net::SocketAddr, path::PathBuf};

use airlock::ca::Instance;
use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(
    version,
    about = "Airlock is a local egress proxy for coding harnesses"
)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Command,
}

#[derive(Subcommand)]
pub enum Command {
    /// Start the proxy listener.
    Serve {
        /// IP loopback address to listen on (port 0 allowed).
        #[arg(long, default_value = "127.0.0.1:8318", conflicts_with = "config")]
        listen: SocketAddr,
        /// Read strict JSON proxy configuration instead of using --listen.
        #[arg(long, value_name = "FILE")]
        config: Option<PathBuf>,
    },
    /// Accept TLS connections redirected by Linux netfilter.
    #[cfg(target_os = "linux")]
    ServeTransparent {
        /// Read the listener and required interception selection from JSON.
        #[arg(long, value_name = "FILE")]
        config: PathBuf,
    },
    /// Manage the private local CA without installing trust.
    Ca {
        #[command(subcommand)]
        command: CaCommand,
    },
}

#[derive(Subcommand)]
pub enum CaCommand {
    /// Check an existing CA without creating or repairing it and print its certificate path.
    Check(CaArgs),
    /// Create or validate a private local CA and print its public certificate path.
    Init {
        #[command(flatten)]
        args: CaArgs,
        /// Provision AIRLOCK_HOME below this existing, trusted parent before initialization.
        #[arg(long, value_name = "DIRECTORY")]
        create_home_under: Option<PathBuf>,
    },
}

#[derive(clap::Args)]
pub struct CaArgs {
    /// The instance whose runtime directory holds the CA.
    #[arg(long, value_name = "NAME", default_value = "default")]
    pub instance: Instance,
}
