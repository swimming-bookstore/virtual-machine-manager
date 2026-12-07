//! CLI entry point for `virtual-machine-worker`. Delegates to the shared Rust library (`src/lib.rs`).

#![deny(unsafe_code)]

use std::io::{self, Write};
use std::path::PathBuf;

use clap::{Parser, Subcommand};

use virtual_machine_worker::{emit, ev, exec_action, run_download, shell, ssh, support_dir, Action, Order};

#[derive(Parser)]
#[command(
    name = "virtual-machine-worker",
    about = "Downloads the Debian 13 installer. SHA512SUMS.sign must verify with the downloaded OpenPGP keyring. A missing signature is a failure."
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Download the Debian 13 installer and check its signature.
    Download {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        #[arg(long)]
        rebuild: bool,
    },
    /// Copy a finished install so later machines skip the installer.
    Snapshot {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
    },
    /// Clone the snapshot into a new machine directory.
    Clone {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        #[arg(long, value_name = "NAME")]
        name: Option<String>,
    },
    /// A first-machine name: "My Debian" plus a short random code.
    Name,
    /// Rename a clone. The folder under machines/ moves with the name.
    Rename {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        #[arg(long, value_name = "NAME")]
        name: String,
    },
    /// Delete a clone. The folder under machines/ is removed. The snapshot is not a clone.
    Delete {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// One SSH attempt. A closed port is not a finished install.
    Ssh {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Discover a guest's IPv4 address from DHCP leases / ARP and check if SSH port 22 is open.
    Ip {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Build an isolated external SSH command or executable `.command` launcher for a guest disk.
    #[command(name = "ssh-command")]
    SshClient {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        #[arg(long, value_name = "IP")]
        ip: Option<String>,
        #[arg(long)]
        launcher: bool,
    },
    /// Open a persistent interactive SSH PTY shell session over JSON lines.
    Shell {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        #[arg(long, value_name = "IP")]
        ip: Option<String>,
        #[arg(long)]
        cols: Option<u16>,
        #[arg(long)]
        rows: Option<u16>,
    },
    /// Record a pause save already written beside the guest disk.
    Pause {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Remove a pause save beside the guest disk.
    Unpause {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Read or update CPU and memory beside the guest disk.
    Hardware {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        #[arg(long)]
        cpu: Option<u32>,
        #[arg(long)]
        memory_gb: Option<u32>,
    },
    /// Read or resize the guest disk image.
    Disk {
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        #[arg(long)]
        gb: Option<u64>,
    },
    /// Inspect snapshot readiness and machines, or the state of one guest disk.
    Status {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        #[arg(long, value_name = "PATH")]
        disk: Option<PathBuf>,
        #[arg(long)]
        prepare: bool,
    },
}

fn die(err: anyhow::Error, step: Option<&str>) -> ! {
    let mut event = ev("error", None, step.map(|_| "fail"));
    event.step = step;
    event.detail = Some(err.to_string());
    emit(event);
    std::process::exit(1);
}

fn run_sync(action: Action) {
    let (code, line) = exec_action(action);
    let _ = writeln!(io::stdout().lock(), "{line}");
    if code != 0 {
        std::process::exit(code);
    }
}

fn main() {
    let cli = Cli::try_parse().unwrap_or_else(|err| err.exit());
    match cli.command {
        Command::Download { dir, rebuild } => {
            let mut order = Order::new();
            let support = dir.unwrap_or_else(support_dir);
            if let Err(err) = run_download(&support, &mut order, rebuild) {
                die(err, order.current());
            }
        }
        Command::Ssh { disk } => {
            shell::own_group();
            match ssh::probe_disk_status(&disk) {
                Ok(outcome) if outcome.verified => {
                    let mut event = ev("ssh", None, Some("done"));
                    event.ip = outcome.ip;
                    event.ssh_ready = Some(true);
                    emit(event);
                }
                Ok(outcome) => {
                    let mut event = ev("ssh", None, Some("wait"));
                    event.ip = outcome.ip;
                    event.ssh_ready = Some(false);
                    if outcome.port_open {
                        event.detail = Some("port-open".to_string());
                    }
                    emit(event);
                    std::process::exit(1);
                }
                Err(err) => die(err, None),
            }
        }
        Command::Shell {
            disk,
            ip,
            cols,
            rows,
        } => {
            if let Err(err) = shell::run(&disk, ip.as_deref(), cols, rows) {
                die(err, None);
            }
        }
        Command::Snapshot { dir } => run_sync(Action::Snapshot { dir }),
        Command::Clone { dir, name } => run_sync(Action::Clone { dir, name }),
        Command::Name => run_sync(Action::Name),
        Command::Rename { dir, disk, name } => run_sync(Action::Rename { dir, disk, name }),
        Command::Delete { dir, disk } => run_sync(Action::Delete { dir, disk }),
        Command::Ip { disk } => run_sync(Action::Ip { disk }),
        Command::SshClient { disk, ip, launcher } => {
            run_sync(Action::SshClient { disk, ip, launcher })
        }
        Command::Pause { disk } => run_sync(Action::Pause { disk }),
        Command::Unpause { disk } => run_sync(Action::Unpause { disk }),
        Command::Hardware {
            disk,
            cpu,
            memory_gb,
        } => run_sync(Action::Hardware {
            disk,
            cpu,
            memory_gb,
        }),
        Command::Disk { disk, gb } => run_sync(Action::Disk { disk, gb }),
        Command::Status { dir, disk, prepare } => run_sync(Action::Status { dir, disk, prepare }),
    }
}
