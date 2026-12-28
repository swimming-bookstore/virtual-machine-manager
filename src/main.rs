//! CLI entry point for `virtual-machine-worker`. Delegates to the shared Rust library (`src/lib.rs`).

use std::io::{self, Write};
use std::path::PathBuf;

use clap::{Parser, Subcommand};

use virtual_machine_worker::{
    emit, ev, exec_action, mcp, plugin, run_download, shell, support_dir, Action, Order,
};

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
    /// Clone the snapshot (or an existing machine) into a new machine directory.
    Clone {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        #[arg(long, value_name = "NAME")]
        name: Option<String>,
        #[arg(long, value_name = "VM")]
        from: Option<String>,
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
    /// Serve the Model Context Protocol (MCP) over stdio for AI agents.
    Mcp {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
    },
    /// Handle Antigravity lifecycle hooks (`PreToolUse` destructive-operation guard).
    #[command(name = "antigravity-hook")]
    AntigravityHook {
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
    },
    /// Discover, manage, and invoke Virtual Machine Manager plugins.
    Plugin {
        #[arg(long, value_name = "PATH", global = true)]
        dir: Option<PathBuf>,
        #[command(subcommand)]
        action: PluginCommand,
    },
    /// Execute a built-in plugin CLI (`vmm-memory`, `vmm-share`, `vmm-ports`, `vmm-checkpoints`) in-process.
    #[command(hide = true, name = "builtin")]
    Builtin {
        id: String,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// OpenSSH `ProxyUseFdpass=yes` dialer for the hypervisor's local `vsock:22` Unix socket.
    #[command(hide = true, name = "vsock-fdpass")]
    VsockFdpass { sock: PathBuf },
}

#[derive(Subcommand)]
enum PluginCommand {
    /// List discovered bundled and user plugins as JSON (globally or for `--vm`).
    List {
        #[arg(long, value_name = "VM")]
        vm: Option<String>,
    },
    /// Enable a discovered plugin (globally or for `--vm`).
    Enable {
        id: String,
        #[arg(long, value_name = "VM")]
        vm: Option<String>,
    },
    /// Disable a discovered plugin (globally or for `--vm`).
    Disable {
        id: String,
        #[arg(long, value_name = "VM")]
        vm: Option<String>,
    },
    /// Install a plugin directory into `<VMM_DIR>/plugins/`.
    Install { path: PathBuf },
    /// Uninstall a user-installed plugin from `<VMM_DIR>/plugins/`.
    Uninstall { id: String },
    /// Run a plugin's binary with `VMM_DIR`, `VMM_PLUGIN_DATA`, and `VMM_PLUGIN_ROOT`.
    Run {
        id: String,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
}

fn die(err: anyhow::Error, step: Option<&str>) -> ! {
    let mut event = ev("error", step, step.map(|_| "fail"));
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
    let cli = Cli::parse();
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
            run_sync(Action::ProbeSsh { disk });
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
        Command::Clone { dir, name, from } => run_sync(Action::Clone { dir, name, from }),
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
        Command::Mcp { dir } => {
            if let Err(err) = mcp::run(dir) {
                let _ = writeln!(io::stderr().lock(), "{err}");
                std::process::exit(1);
            }
        }
        Command::AntigravityHook { dir } => {
            if mcp::run_antigravity_hook(dir).is_err() {
                let _ = writeln!(io::stdout().lock(), "{{}}");
            }
        }
        Command::Plugin { dir, action } => {
            let support = dir.unwrap_or_else(support_dir);
            if let Err(err) = run_plugin_cmd(&support, action) {
                let _ = writeln!(io::stderr().lock(), "error: {err}");
                std::process::exit(1);
            }
        }
        Command::Builtin { id, args } => {
            if let Err(err) = plugin::run_builtin_cli(&id, &args) {
                let _ = writeln!(io::stderr().lock(), "error: {err}");
                std::process::exit(1);
            }
        }
        Command::VsockFdpass { sock } => {
            if let Err(err) = virtual_machine_worker::ssh::vsock_fdpass(&sock) {
                let _ = writeln!(io::stderr().lock(), "{err}");
                std::process::exit(1);
            }
        }
    }
}

fn resolve_vm_disk(support: &std::path::Path, vm: Option<&str>) -> anyhow::Result<Option<PathBuf>> {
    match vm.map(str::trim).filter(|s| !s.is_empty()) {
        Some(q) => {
            let entry = virtual_machine_worker::snapshot::resolve_machine(support, q)?;
            Ok(Some(PathBuf::from(entry.disk)))
        }
        None => Ok(None),
    }
}

fn run_plugin_cmd(support: &std::path::Path, action: PluginCommand) -> anyhow::Result<()> {
    match action {
        PluginCommand::List { vm } => {
            let disk = resolve_vm_disk(support, vm.as_deref())?;
            let list = plugin::discover_for(support, disk.as_deref());
            println!("{}", serde_json::to_string_pretty(&list)?);
            Ok(())
        }
        PluginCommand::Enable { id, vm } => {
            let info = match resolve_vm_disk(support, vm.as_deref())? {
                Some(disk) => plugin::set_machine_enabled(support, &disk, &id, true)?,
                None => plugin::set_enabled(support, &id, true)?,
            };
            println!("{}", serde_json::to_string_pretty(&info)?);
            Ok(())
        }
        PluginCommand::Disable { id, vm } => {
            let info = match resolve_vm_disk(support, vm.as_deref())? {
                Some(disk) => plugin::set_machine_enabled(support, &disk, &id, false)?,
                None => plugin::set_enabled(support, &id, false)?,
            };
            println!("{}", serde_json::to_string_pretty(&info)?);
            Ok(())
        }
        PluginCommand::Install { path } => {
            let info = plugin::install(support, &path)?;
            println!("{}", serde_json::to_string_pretty(&info)?);
            Ok(())
        }
        PluginCommand::Uninstall { id } => {
            plugin::uninstall(support, &id)?;
            println!(r#"{{"uninstalled": "{id}"}}"#);
            Ok(())
        }
        PluginCommand::Run { id, args } => {
            let code = plugin::run_cli(support, &id, &args)?;
            if code != 0 {
                std::process::exit(code);
            }
            Ok(())
        }
    }
}
