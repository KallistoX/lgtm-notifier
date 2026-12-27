use lgtm_notifier::{
    VERSION,
    authorities::Authorities,
    config::Config,
    date::Date,
    memory::Keeper,
    notifier::Notifier,
    pair::{Pair, Refusal, Screen},
    problem::Problem,
};
use signal_hook::consts::{SIGHUP, SIGINT, SIGTERM};
use std::{
    env,
    io::{IsTerminal, Write, stdout},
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
        Some("pair") => return pair(),
        Some("version") => println!("{VERSION}"),
        Some(_) => {
            println!("Usage: lgtm-notifier [pair|health|version]");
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
    for signal in [SIGTERM, SIGINT] {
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
    let authorities = authorities(&config)?;
    log(&format!("lgtm-notifier {VERSION} started. Looking every {} seconds.", config.interval));
    Ok(Notifier::new(config, authorities, variable, Rc::new(log), VERSION, Duration::from_secs(2)))
}

fn authorities(c: &Config) -> Result<Authorities, Problem> {
    c.ca_file.as_deref().map_or_else(|| Ok(Authorities::usual()), Authorities::with_own).map_err(Problem::BadCertificates)
}

/// Beside the running notifier, in the same container.
fn pair() -> ExitCode {
    // If the window is gone, there is nobody left to tell.
    let print = |text: &str| drop(writeln!(stdout(), "{text}"));
    let stop = Arc::new(AtomicBool::new(false));
    for signal in [SIGTERM, SIGINT, SIGHUP] {
        // The second time it ends at once, in this order.
        signal_hook::flag::register_conditional_shutdown(signal, 1, stop.clone()).expect("all of them may be caught");
        signal_hook::flag::register(signal, stop.clone()).expect("all of them may be caught");
    }
    let paired = Config::read(variable).and_then(|c| authorities(&c).map(|a| (c, a))).map_err(Refusal::Problem).and_then(|(config, authorities)| {
        let interval = Duration::from_secs(2);
        Pair { config: &config, authorities: &authorities, environment: variable, print: &print, screen: screen(), stop: &stop, interval }.run()
    });
    match paired {
        Ok(_) => ExitCode::SUCCESS,
        Err(why) => {
            print(&format!("\n{}", why.text()));
            ExitCode::FAILURE
        }
    }
}
fn screen() -> Screen {
    if !stdout().is_terminal() {
        return Screen::Pipe;
    }
    // Some versions of Docker only pass the size on a moment later.
    let size = (0..10).find_map(|n| {
        thread::sleep(Duration::from_millis(if n == 0 { 0 } else { 100 }));
        rustix::termios::tcgetwinsize(stdout()).ok().map(|s| (s.ws_col.into(), s.ws_row.into())).filter(|s| *s != (0, 0))
    });
    Screen::Terminal { size }
}

/// For the container. Reads only the state, so it needs no open port.
fn is_healthy() -> bool {
    Config::read(variable).is_ok_and(|c| Keeper::read(&c.state).and_then(|m| m.healthy_until).is_some_and(|t| t > Date::now()))
}
