use lgtm_notifier::{VERSION, authorities::Authorities, config::Config, date::Date, memory::Keeper, notifier::Notifier, problem::Problem};
use std::{
    env,
    io::{Write, stdout},
    process::ExitCode,
    rc::Rc,
    sync::{Arc, atomic::AtomicBool},
    thread,
    time::Duration,
};

fn main() -> ExitCode {
    match env::args().nth(1).as_deref() {
        None => run(),
        Some("health") => return if is_healthy() { ExitCode::SUCCESS } else { ExitCode::FAILURE },
        Some("version") => println!("{VERSION}"),
        Some(_) => {
            println!("Usage: lgtm-notifier [health|version]");
            return ExitCode::from(2);
        }
    }
    ExitCode::SUCCESS
}

fn variable(name: &str) -> Option<String> {
    // Something that is no text counts as a value that does not work, not as missing.
    env::var_os(name).map(|v| v.to_string_lossy().into_owned())
}

/// For `docker logs`.
fn log(text: &str) {
    // Nobody to tell if that fails.
    let _ = writeln!(stdout(), "{} {text}", Date::now().text());
}

/// Never ends on its own. A container that ends would start over and over again, and the reason would be hard to find in the log.
fn run() {
    // The first process in a container only gets signals it asks for. The state is always complete on disk, so it can end at any time.
    for signal in [signal_hook::consts::SIGTERM, signal_hook::consts::SIGINT] {
        signal_hook::flag::register_conditional_shutdown(signal, 0, Arc::new(AtomicBool::new(true))).expect("both may be caught");
    }
    match prepared() {
        Ok(n) => n.run(),
        Err(p) => loop {
            log(&format!("PROBLEM: {}", p.text()));
            thread::sleep(Duration::from_secs(3600));
        },
    }
}
fn prepared() -> Result<Notifier, Problem> {
    let config = Config::read(variable)?;
    let authorities = config.ca_file.as_deref().map_or_else(|| Ok(Authorities::usual()), Authorities::with_own).map_err(Problem::BadCertificates)?;
    log(&format!("lgtm-notifier {VERSION} started. Looking every {} seconds.", config.interval));
    Ok(Notifier::new(config, authorities, variable, Rc::new(log), VERSION, Duration::from_secs(2)))
}

/// For the container. Reads only the state, so it needs no open port.
fn is_healthy() -> bool {
    Config::read(variable).is_ok_and(|c| Keeper::read(&c.state).and_then(|m| m.healthy_until).is_some_and(|t| t > Date::now()))
}
