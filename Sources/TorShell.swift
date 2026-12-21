import Foundation
import Darwin

// MARK: - Pseudo-terminal child process

/// Runs a program on a pseudo-terminal, like Terminal.app runs your shell.
final class PTYProcess {
    private(set) var pid: pid_t = 0
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private let readQueue = DispatchQueue(label: "bluesecc.pty.read")
    private let writeQueue = DispatchQueue(label: "bluesecc.pty.write")

    private let lock = NSLock()
    private var pending = Data()
    private var flushScheduled = false
    private var readPaused = false
    private var closed = false              // touched on writeQueue only
    private var finished = false            // main thread only

    /// Output from the program, delivered on the main thread.
    var onOutput: ((Data) -> Void)?
    /// Exit code (128 + signal when killed by a signal), delivered on the main thread.
    var onExit: ((Int32) -> Void)?

    struct SpawnError: Error, CustomStringConvertible {
        let code: Int32
        var description: String { "forkpty failed: \(String(cString: strerror(code)))" }
    }

    private static let TIOCSWINSZ: UInt = 0x8008_7467      // _IOW('t', 103, struct winsize)

    func start(path: String, arguments: [String], environment: [String: String],
               directory: String, cols: Int, rows: Int) throws {
        // Everything the child needs is prepared before fork():
        // after fork only async-signal-safe calls are allowed.
        let argv = Self.cStringArray([path] + arguments)
        let envp = Self.cStringArray(environment.map { "\($0.key)=\($0.value)" })
        let cPath = strdup(path)
        let cDir = strdup(directory)
        defer {
            Self.freeCStringArray(argv)
            Self.freeCStringArray(envp)
            free(cPath)
            free(cDir)
        }
        let maxFD = min(getdtablesize(), 10_240)
        var term = Self.defaultTermios()
        var size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols),
                           ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1

        let child = forkpty(&master, nil, &term, &size)
        if child < 0 { throw SpawnError(code: errno) }
        if child == 0 {
            // child: default signal handling, empty signal mask, no inherited descriptors
            _ = signal(SIGHUP, SIG_DFL)
            _ = signal(SIGINT, SIG_DFL)
            _ = signal(SIGQUIT, SIG_DFL)
            _ = signal(SIGPIPE, SIG_DFL)
            _ = signal(SIGTERM, SIG_DFL)
            _ = signal(SIGCHLD, SIG_DFL)
            _ = signal(SIGALRM, SIG_DFL)
            _ = signal(SIGTSTP, SIG_DFL)
            _ = signal(SIGTTIN, SIG_DFL)
            _ = signal(SIGTTOU, SIG_DFL)
            _ = signal(SIGUSR1, SIG_DFL)
            _ = signal(SIGUSR2, SIG_DFL)
            var none: sigset_t = 0
            _ = sigprocmask(SIG_SETMASK, &none, nil)
            var d: Int32 = 3
            while d < maxFD {
                _ = close(d)
                d += 1
            }
            _ = chdir(cDir)
            _ = execve(cPath, argv, envp)
            _exit(127)
        }

        pid = child
        fd = master
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: readQueue)
        source.setEventHandler { [weak self] in
            let n = read(master, buffer, 65_536)
            if n > 0 {
                self?.enqueue(Data(bytes: buffer, count: n))
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                source.cancel()                         // EOF / EIO: the terminal was closed
            }
        }
        source.setCancelHandler { [weak self] in
            buffer.deallocate()
            self?.closeMaster()
        }
        readSource = source
        source.resume()

        let exit = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .main)
        exit.setEventHandler { [weak self] in self?.reap() }
        exitSource = exit
        exit.resume()
    }

    /// Bytes typed by the user (or terminal replies) to the program.
    func write(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        writeQueue.async { [self] in
            guard !closed else { return }
            var offset = 0
            while offset < bytes.count {
                let n = bytes.withUnsafeBytes { raw in
                    Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                }
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN) {
                    usleep(2_000)
                } else {
                    break
                }
            }
        }
    }

    /// Tells the program the new window size (it receives SIGWINCH).
    func resize(cols: Int, rows: Int) {
        var size = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: cols),
                           ws_xpixel: 0, ws_ypixel: 0)
        writeQueue.async { [self] in
            guard !closed else { return }
            _ = ioctl(fd, Self.TIOCSWINSZ, &size)
        }
    }

    func terminate() {
        if pid > 0 { kill(pid, SIGHUP) }
    }

    // MARK: internals

    private func enqueue(_ data: Data) {                // readQueue
        lock.lock()
        pending.append(data)
        let schedule = !flushScheduled
        flushScheduled = true
        let pause = pending.count > 4_000_000 && !readPaused
        if pause { readPaused = true }
        lock.unlock()
        if pause { readSource?.suspend() }          // back-pressure for floods like `yes`
        if schedule { DispatchQueue.main.async { [weak self] in self?.flush() } }
    }

    private func flush() {                             // main
        lock.lock()
        let count = min(pending.count, 262_144)         // keep the UI responsive during floods
        let chunk = pending.prefix(count)
        pending.removeFirst(count)
        let more = !pending.isEmpty
        flushScheduled = more
        let resume = readPaused && pending.count < 1_000_000
        if resume { readPaused = false }
        lock.unlock()
        if resume { readSource?.resume() }
        if !chunk.isEmpty { onOutput?(Data(chunk)) }
        if more { DispatchQueue.main.async { [weak self] in self?.flush() } }
    }

    private func reap() {                              // main
        var status: Int32 = 0
        guard waitpid(pid, &status, WNOHANG) == pid else { return }
        let signaled = status & 0x7f
        let code: Int32 = signaled == 0 ? (status >> 8) & 0xff : 128 + signaled
        exitSource?.cancel()
        exitSource = nil
        // give the last bytes a moment to arrive before reporting the exit
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.finish(code) }
    }

    private func finish(_ code: Int32) {               // main
        guard !finished else { return }
        finished = true
        lock.lock()
        let rest = pending
        pending.removeAll()
        flushScheduled = false
        let paused = readPaused
        readPaused = false
        lock.unlock()
        if !rest.isEmpty { onOutput?(rest) }
        if paused { readSource?.resume() }
        readSource?.cancel()
        readSource = nil
        pid = 0
        onExit?(code)
    }

    private func closeMaster() {
        writeQueue.async { [self] in
            guard !closed else { return }
            closed = true
            close(fd)
        }
    }

    private static func defaultTermios() -> termios {
        var t = termios()
        t.c_iflag = tcflag_t(ICRNL | IXON | IXANY | IMAXBEL | BRKINT | IUTF8)
        t.c_oflag = tcflag_t(OPOST | ONLCR)
        t.c_cflag = tcflag_t(CREAD | CS8 | HUPCL)
        t.c_lflag = tcflag_t(ICANON | ISIG | IEXTEN | ECHO | ECHOE | ECHOK | ECHOKE | ECHOCTL)
        t.c_ispeed = speed_t(B38400)
        t.c_ospeed = speed_t(B38400)
        withUnsafeMutableBytes(of: &t.c_cc) { cc in
            cc[Int(VEOF)] = 4          // ^D
            cc[Int(VEOL)] = 0xff
            cc[Int(VEOL2)] = 0xff
            cc[Int(VERASE)] = 0x7f     // DEL
            cc[Int(VWERASE)] = 23      // ^W
            cc[Int(VKILL)] = 21        // ^U
            cc[Int(VREPRINT)] = 18     // ^R
            cc[Int(VINTR)] = 3         // ^C
            cc[Int(VQUIT)] = 0x1c      // ^\
            cc[Int(VSUSP)] = 26        // ^Z
            cc[Int(VDSUSP)] = 25       // ^Y
            cc[Int(VSTART)] = 17       // ^Q
            cc[Int(VSTOP)] = 19        // ^S
            cc[Int(VLNEXT)] = 22       // ^V
            cc[Int(VDISCARD)] = 15     // ^O
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
            cc[Int(VSTATUS)] = 20      // ^T
        }
        return t
    }

    private static func cStringArray(_ strings: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let p = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: strings.count + 1)
        for (i, s) in strings.enumerated() { p[i] = strdup(s) }
        p[strings.count] = nil
        return p
    }

    private static func freeCStringArray(_ p: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
        var i = 0
        while let s = p[i] {
            free(s)
            i += 1
        }
        p.deallocate()
    }
}

// MARK: - Files that force the shell through Tor

/// Writes the sandbox profile, proxychains config and zsh startup files the Tor shell runs with.
/// Layers: (1) a Seatbelt sandbox lets processes connect only to Tor's local ports, so anything
/// that is not routed fails instead of leaking (DNS included); (2) proxychains-ng is injected into
/// every non-system program to send its TCP connections and DNS lookups through Tor; (3) curl, git
/// and ssh get explicit Tor proxy settings because system binaries ignore injected libraries.
enum TorShellFiles {
    struct Layout {
        let home: URL
        let zdotdir: URL
        let sandboxProfile: URL
    }

    static let socksHost = "127.0.0.1"
    static let socksPort = 9050

    static func prepare() throws -> Layout {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let home = support.appendingPathComponent("BLUESECC Tor Map/torshell", isDirectory: true)
        let zdot = home.appendingPathComponent("zdotdir", isDirectory: true)
        let bin = home.appendingPathComponent("bin", isDirectory: true)
        for dir in [home, zdot, bin] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)

        let lib = ["/opt/homebrew/lib/libproxychains4.dylib", "/usr/local/lib/libproxychains4.dylib"]
            .first { fm.isReadableFile(atPath: $0) }
        let proxychains = ["/opt/homebrew/bin/proxychains4", "/usr/local/bin/proxychains4"]
            .first { fm.isExecutableFile(atPath: $0) }

        let profile = home.appendingPathComponent("sandbox.sb")
        try write(sandboxProfile, to: profile)
        try write(proxychainsConf, to: home.appendingPathComponent("proxychains.conf"))
        try write("proxy = \"socks5h://\(socksHost):\(socksPort)\"\n", to: home.appendingPathComponent(".curlrc"))
        try write(zshenv, to: zdot.appendingPathComponent(".zshenv"))
        try write(chain(".zprofile"), to: zdot.appendingPathComponent(".zprofile"))
        try write(zshrc(lib: lib), to: zdot.appendingPathComponent(".zshrc"))
        try write(chain(".zlogin"), to: zdot.appendingPathComponent(".zlogin"))
        try write("\(socksHost):\(TorControl.dnsPort)\n", to: home.appendingPathComponent("resolvers.txt"))
        try write(pcScript(proxychains), to: bin.appendingPathComponent("pc"), executable: true)
        try installShims(in: bin, proxychains: proxychains)
        return Layout(home: home, zdotdir: zdot, sandboxProfile: profile)
    }

    // MARK: PATH shims
    // macOS strips DYLD_* variables whenever a protected system binary runs (xargs, env, find,
    // /bin/sh scripts, #!/usr/bin/env …), so a program started *through* one of those would lose
    // proxychains and be blocked by the sandbox. A shim for every Homebrew / Go / Cargo / local
    // tool sits first in PATH and re-enters proxychains, so those programs stay routed too.

    private static let notShimmed: Set<String> = ["brew", "proxychains4", "proxychains", "proxychains4-daemon",
                                                  "pc", "tor", "tor-gencert", "torify", "torsocks"]

    private static func installShims(in bin: URL, proxychains: String?) throws {
        let fm = FileManager.default
        var names = Set<String>()
        if proxychains != nil {
            let home = NSHomeDirectory()
            let dirs = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/local/sbin",
                        "\(home)/go/bin", "\(home)/.cargo/bin", "\(home)/.local/bin", "\(home)/bin"]
            for dir in dirs {
                for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? []
                where !name.hasPrefix(".") && !notShimmed.contains(name) {
                    var isDir: ObjCBool = false
                    let path = dir + "/" + name
                    if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
                       fm.isExecutableFile(atPath: path) {
                        names.insert(name)
                    }
                }
            }
            try write(shimScript(proxychains!), to: bin.appendingPathComponent(".shim"), executable: true)
        }
        // keep existing shims that are still wanted, drop stale ones, add new ones
        for name in (try? fm.contentsOfDirectory(atPath: bin.path)) ?? [] where name != ".shim" && name != "pc" {
            let path = bin.path + "/" + name
            if names.contains(name), (try? fm.destinationOfSymbolicLink(atPath: path)) == ".shim" {
                names.remove(name)
            } else {
                try? fm.removeItem(atPath: path)
            }
        }
        for name in names {
            try? fm.createSymbolicLink(atPath: bin.path + "/" + name, withDestinationPath: ".shim")
        }
    }

    private static func shimScript(_ proxychains: String) -> String {
        """
        #!/bin/sh
        # BLUESECC Tor shell shim (generated): runs the real program through Tor with proxychains-ng.
        name=${0##*/}
        dir=${0%/*}
        real=
        IFS=:
        for d in $PATH; do
          [ -n "$d" ] || continue
          [ -x "$d/$name" ] && [ ! -d "$d/$name" ] || continue
          [ "$d/$name" -ef "$0" ] && continue
          real=$d/$name
          break
        done
        unset IFS
        [ -n "$real" ] || { echo "$name: command not found" >&2; exit 127; }
        # ProjectDiscovery tools do their own UDP DNS: point them at Tor's DNSPort
        case $name in
          httpx|katana|naabu|dnsx|nuclei) set -- -r "$dir/../resolvers.txt" "$@" ;;
        esac
        exec "\(proxychains)" -q -f "$dir/../proxychains.conf" "$real" "$@"

        """
    }

    private static func write(_ text: String, to url: URL, executable: Bool = false) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644],
                                              ofItemAtPath: url.path)
    }

    // Outbound network is denied except Tor's SOCKS and control ports (and the local ssh-agent).
    // Blocking everything else also blocks the system DNS resolver, so lookups cannot leak.
    private static let sandboxProfile = """
    (version 1)
    (allow default)
    (deny network-outbound)
    (allow network-outbound (remote ip "localhost:9050"))
    (allow network-outbound (remote ip "localhost:9051"))
    (allow network-outbound (remote ip "localhost:9053"))
    (allow network-outbound (remote unix-socket (path-regex #"^/private/tmp/com\\.apple\\.launchd\\.[^/]+/Listeners$")))

    """

    private static let proxychainsConf = """
    # generated by BLUESECC Tor Map
    strict_chain
    quiet_mode
    proxy_dns
    remote_dns_subnet 224
    tcp_read_time_out 15000
    tcp_connect_time_out 8000
    localnet 127.0.0.0/255.0.0.0
    [ProxyList]
    socks5 \(socksHost) \(socksPort)

    """

    // Each startup file first runs the user's own one (with ZDOTDIR pointing at it), so the
    // shell keeps their aliases, PATH and prompt; the Tor settings are applied afterwards.
    private static let zshenv = #"""
    # BLUESECC Tor shell — generated by BLUESECC Tor Map, rewritten on every launch
    typeset -g __BLUESECC_ZDOT="$ZDOTDIR"
    ZDOTDIR="$HOME"
    [[ -r "$HOME/.zshenv" ]] && source "$HOME/.zshenv"
    typeset -g __BLUESECC_USER_ZDOT="${ZDOTDIR:-$HOME}"
    ZDOTDIR="$__BLUESECC_ZDOT"

    """#

    private static func chain(_ file: String) -> String {
        #"""
        # BLUESECC Tor shell — generated by BLUESECC Tor Map
        ZDOTDIR="$__BLUESECC_USER_ZDOT"
        [[ -r "$__BLUESECC_USER_ZDOT/\#(file)" ]] && source "$__BLUESECC_USER_ZDOT/\#(file)"
        ZDOTDIR="$__BLUESECC_ZDOT"

        """#
    }

    private static func pcScript(_ proxychains: String?) -> String {
        guard let proxychains else {
            return "#!/bin/sh\necho 'pc: proxychains-ng is not installed (brew install proxychains-ng)' >&2\nexit 1\n"
        }
        return """
        #!/bin/sh
        # Run one command through Tor with proxychains. Use it after xargs / find -exec / env,
        # which drop the automatic routing because they are protected system binaries.
        exec "\(proxychains)" -q -f "$BLUESECC_TOR_HOME/proxychains.conf" "$@"

        """
    }

    private static func zshrc(lib: String?) -> String {
        let socks = "\(socksHost):\(socksPort)"
        let inject: String
        if let lib {
            inject = #"""
            if [[ -r "\#(lib)" ]]; then
              export PROXYCHAINS_CONF_FILE="$BLUESECC_TOR_HOME/proxychains.conf"
              export PROXYCHAINS_QUIET_MODE=1
              export DYLD_INSERT_LIBRARIES="\#(lib)"
              export DYLD_FORCE_FLAT_NAMESPACE=1
            fi
            """#
        } else {
            inject = #"""
            print -P "%F{214}[!] proxychains-ng not found: only curl, git and ssh are routed. Install it: brew install proxychains-ng%f"
            """#
        }
        return #"""
        # BLUESECC Tor shell — generated by BLUESECC Tor Map, rewritten on every launch
        ZDOTDIR="$__BLUESECC_USER_ZDOT"
        [[ -r "$__BLUESECC_USER_ZDOT/.zshrc" ]] && source "$__BLUESECC_USER_ZDOT/.zshrc"
        ZDOTDIR="$__BLUESECC_ZDOT"

        # ---- route everything through Tor ----------------------------------------------
        export BLUESECC_TOR_SHELL=1
        typeset -U path
        path=("$BLUESECC_TOR_HOME/bin" $path)
        for __bluesecc_p in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin "$HOME/go/bin"; do
          [[ -d "$__bluesecc_p" ]] && path+=("$__bluesecc_p")
        done
        unset __bluesecc_p

        # curl (incl. /usr/bin/curl), git and ssh: explicit Tor proxy settings
        export CURL_HOME="$BLUESECC_TOR_HOME"
        export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.proxy GIT_CONFIG_VALUE_0="socks5h://\#(socks)"
        export GIT_SSH_COMMAND="ssh -o ProxyCommand='nc -X 5 -x \#(socks) %h %p'"
        export RSYNC_RSH="$GIT_SSH_COMMAND"
        alias ssh="ssh -o ProxyCommand='nc -X 5 -x \#(socks) %h %p'"
        alias scp="scp -o ProxyCommand='nc -X 5 -x \#(socks) %h %p'"
        alias sftp="sftp -o ProxyCommand='nc -X 5 -x \#(socks) %h %p'"

        # every other program (Homebrew, Go, Python, Node …): proxychains-ng, DNS included
        \#(inject)

        # separate history for the Tor shell
        HISTFILE="$BLUESECC_TOR_HOME/zsh_history"
        (( SAVEHIST > 0 )) || SAVEHIST=5000
        (( HISTSIZE >= SAVEHIST )) || HISTSIZE=$SAVEHIST

        # Home / End / Delete keys
        bindkey '^[[H' beginning-of-line;  bindkey '^[OH' beginning-of-line
        bindkey '^[[F' end-of-line;        bindkey '^[OF' end-of-line
        bindkey '^[[3~' delete-char

        torip() {
          /usr/bin/curl -s --max-time 30 https://check.torproject.org/api/ip \
            || { print -u2 "torip: Tor is not reachable on \#(socks)"; return 1; }
          print
        }

        newnym() {
          local cookie="$BLUESECC_TOR_COOKIE" reply
          [[ -r "$cookie" ]] || { print -u2 "newnym: cannot read $cookie"; return 1; }
          reply=$(printf 'AUTHENTICATE %s\r\nSIGNAL NEWNYM\r\nQUIT\r\n' "$(/usr/bin/xxd -p -c 256 "$cookie")" \
                  | /usr/bin/nc -w 5 127.0.0.1 9051)
          if [[ "$reply" == *"250 OK"*"250 OK"* ]]; then
            print "new Tor identity requested (Tor allows one about every 10 s)"
          else
            print -u2 "newnym: ${reply:-no answer from Tor on 127.0.0.1:9051}"; return 1
          fi
        }

        nopc() { ( unset DYLD_INSERT_LIBRARIES DYLD_FORCE_FLAT_NAMESPACE; "$@" ) }

        # .code FILE…  open files in BLUESECC Code, the app's VS Code style editor
        .code() {
          if (( $# == 0 )); then
            printf '\e]1337;BlueseccCode=%s;\a' "$BLUESECC_CODE_TOKEN"
            print -P "usage: %F{81}.code%f FILE…   open files in BLUESECC Code (a new file is created on save)"
            return 0
          fi
          local f abs ret=0
          for f in "$@"; do
            abs=${f:a}
            if [[ -d "$abs" ]]; then
              print -u2 ".code: $f is a folder: open a file inside it"; ret=1; continue
            fi
            if [[ -e "$abs" && ! -r "$abs" ]]; then
              print -u2 ".code: cannot read $f"; ret=1; continue
            fi
            printf '\e]1337;BlueseccCode=%s;%s\a' "$BLUESECC_CODE_TOKEN" "$(print -rn -- "$abs" | /usr/bin/base64)"
          done
          return $ret
        }
        (( $+functions[compdef] )) && compdef _files .code

        torhelp() {
          print -P "%F{81}%BBLUESECC Tor shell%b%f"
          print -P "  Everything you run here is sandboxed: the only network it can reach is Tor"
          print -P "  (\#(socks)). A program that is not routed fails instead of leaking your IP or DNS."
          print
          print -P "  %F{81}routed%f   Homebrew / Go / Python / Node tools (subfinder, httpx, nuclei, katana, ffuf,"
          print -P "           sqlmap, git …) through proxychains-ng — also when started by xargs, env or scripts"
          print -P "           curl, git, ssh, scp, sftp through Tor proxy settings"
          print -P "  %F{81}DNS%f      lookups go through Tor; httpx, nuclei, katana, naabu, dnsx use Tor's DNS"
          print -P "           (127.0.0.1:\#(TorControl.dnsPort)) automatically · A records: dig @127.0.0.1 -p \#(TorControl.dnsPort) example.com"
          print -P "  %F{214}TCP only%f ping, traceroute, raw/UDP scans (nmap -sS/-sU, masscan) cannot work over Tor:"
          print -P "           use nmap -sT -Pn -n <ip>. Other macOS system tools (/usr/bin) are blocked, not routed."
          print
          print -P "  %F{81}torip%f   show the exit IP      %F{81}newnym%f  ask Tor for a new identity"
          print -P "  %F{81}pc%f CMD  force proxychains      %F{81}nopc%f CMD run without proxychains (still no direct network)"
          print -P "  %F{81}.code%f FILE  edit a file in BLUESECC Code (VS Code editor: HTML tags close themselves, Emmet)"
        }

        # [tor] prompt tag
        typeset -g __BLUESECC_TAG='%F{81}%B[tor]%b%f '
        __bluesecc_prompt() { [[ "$PROMPT" == "$__BLUESECC_TAG"* ]] || PROMPT="$__BLUESECC_TAG$PROMPT"; }
        autoload -Uz add-zsh-hook && add-zsh-hook precmd __bluesecc_prompt

        print -P "%F{81}%B▌ BLUESECC TOR SHELL%b%f  %F{250}all traffic + DNS → Tor (\#(socks)) · direct connections blocked%f"
        print -P "%F{81}▌%f %F{245}torip%f exit IP · %F{245}newnym%f new identity · %F{245}.code%f FILE editor · %F{245}torhelp%f notes"
        print

        """#
    }
}

// MARK: - The app's shell session (survives hiding the console)

protocol TerminalDisplay: AnyObject {
    func terminalDidChange()
}

final class TorShellSession {
    static let shared = TorShellSession()

    let screen = TerminalScreen(cols: 100, rows: 30)
    weak var display: TerminalDisplay?
    private(set) var isRunning = false
    private var hasStarted = false
    private var preparing = false
    private var pty: PTYProcess?

    private init() {
        screen.onResponse = { [weak self] bytes in self?.pty?.write(bytes) }
        screen.onOSC = { [weak self] text in self?.handleOSC(text) }
    }

    /// Random per app launch. `.code` sends it along, so text that some program prints
    /// (a web page, a log file) cannot open files in the editor.
    private let codeToken = UUID().uuidString

    /// `.code file` in the shell prints ESC ] 1337 ; BlueseccCode=<token>;<base64 path> BEL.
    private func handleOSC(_ text: String) {
        let prefix = "1337;BlueseccCode="
        guard text.hasPrefix(prefix) else { return }
        let rest = text.dropFirst(prefix.count)
        guard let semi = rest.firstIndex(of: ";"), rest[..<semi].utf8.elementsEqual(codeToken.utf8) else { return }
        let payload = String(rest[rest.index(after: semi)...])
        var path: String?
        if !payload.isEmpty {
            guard let data = Data(base64Encoded: payload), let p = String(data: data, encoding: .utf8),
                  p.hasPrefix("/") else { return }
            path = p
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { CodeEditorStore.shared.open(path: path) }
        }
    }

    /// First time the console is shown. After the shell exits, Return starts a new one.
    func startIfNeeded() {
        if !hasStarted { start() }
    }

    func start() {
        guard !isRunning, !preparing else { return }
        hasStarted = true
        preparing = true
        DispatchQueue.global(qos: .userInitiated).async { TorControl.ensureDNSPort() }
        // writing configs and ~2,000 PATH shims stays off the main thread
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try TorShellFiles.prepare() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.preparing = false
                switch result {
                case .success(let layout): self.launch(layout)
                case .failure(let error): self.note("could not prepare the Tor shell: \(error.localizedDescription)", color: 203)
                }
            }
        }
    }

    private func launch(_ layout: TorShellFiles.Layout) {
        var env = ProcessInfo.processInfo.environment
        let drop: Set<String> = ["TERM_SESSION_ID", "TMUX", "TMUX_PANE", "ITERM_SESSION_ID", "TERM_PROGRAM_VERSION",
                                 "__CFBundleIdentifier", "XPC_SERVICE_NAME", "XPC_FLAGS", "OLDPWD", "PWD", "SHLVL", "_"]
        for key in env.keys where key.hasPrefix("DYLD_") || drop.contains(key) { env[key] = nil }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "BLUESECC"
        env["SHELL"] = "/bin/zsh"
        env["ZDOTDIR"] = layout.zdotdir.path
        env["BLUESECC_TOR_HOME"] = layout.home.path
        env["BLUESECC_TOR_COOKIE"] = TorControl.cookiePath
        env["BLUESECC_CODE_TOKEN"] = codeToken
        if env["HOME"] == nil { env["HOME"] = NSHomeDirectory() }
        if env["USER"] == nil { env["USER"] = NSUserName() }
        if env["LOGNAME"] == nil { env["LOGNAME"] = NSUserName() }
        if env["PATH"] == nil { env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin" }
        if env["LANG"] == nil && env["LC_ALL"] == nil && env["LC_CTYPE"] == nil { env["LANG"] = "en_US.UTF-8" }

        let process = PTYProcess()
        process.onOutput = { [weak self] data in
            guard let self else { return }
            self.screen.feed(data)
            self.display?.terminalDidChange()
        }
        process.onExit = { [weak self] code in self?.exited(code) }
        do {
            try process.start(path: "/usr/bin/sandbox-exec",
                              arguments: ["-f", layout.sandboxProfile.path, "/bin/zsh", "-l"],
                              environment: env,
                              directory: env["HOME"] ?? NSHomeDirectory(),
                              cols: screen.cols, rows: screen.rows)
            pty = process
            isRunning = true
        } catch {
            note("could not start the Tor shell: \(error)", color: 203)
        }
        display?.terminalDidChange()
    }

    /// Keyboard input. When the shell has ended, Return starts a new one.
    func send(_ bytes: [UInt8]) {
        if isRunning {
            pty?.write(bytes)
        } else if bytes == [0x0D] {
            start()
        }
    }

    func resize(cols: Int, rows: Int) {
        guard cols != screen.cols || rows != screen.rows else { return }
        screen.resize(cols: cols, rows: rows)
        pty?.resize(cols: cols, rows: rows)
        display?.terminalDidChange()
    }

    /// ⌘K: drop the scrollback and let the shell redraw its prompt at the top.
    func clear() {
        screen.clearScrollback()
        if isRunning {
            pty?.write([0x0C])
        } else {
            screen.feed(Data("\u{1B}[H\u{1B}[2J".utf8))
        }
        display?.terminalDidChange()
    }

    func terminate() {
        pty?.terminate()
    }

    private func exited(_ code: Int32) {
        isRunning = false
        pty = nil
        note("tor shell exited (code \(code)) — press Return to start a new one", color: 244)
    }

    private func note(_ text: String, color: Int) {
        screen.feed(Data("\r\n\u{1B}[0m\u{1B}[38;5;\(color)m[\(text)]\u{1B}[0m\r\n".utf8))
        display?.terminalDidChange()
    }
}
