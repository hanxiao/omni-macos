#!/usr/bin/env python3
"""Runs the setup steps of llms.txt as an agent's shell runs them on a Mac with a new install of Omni.

  python3 Tools/site/llms-probe.py <new scratch dir> [llms.txt]
  git show HEAD:site/omni/llms.txt > /tmp/old.txt && python3 Tools/site/llms-probe.py <new dir> /tmp/old.txt

Omni must be in /Applications and open (it is asked to search, never changed). Every command in backticks under
"Set it up for a user" is run as it is written, in a shell with no profile and the PATH of a Mac that has Homebrew
and nothing else, with two exchanges so that nothing of the user's is written: "~/" is a home in the scratch dir,
and Claude Code and Codex keep their configuration there. What is not run: the install itself (brew, the DMG),
a span with a <placeholder>, and the MCP server by itself (`claude mcp list` starts it instead). So the text
carries no command in backticks that does not run as it stands.

A command fails when it ends with a status other than 0, leaves an empty file where it wrote one, or adds an MCP
server that Claude Code then cannot connect to. One that names the HTTP port is not a failure while the port is
closed: HTTP is off in a new install and the text has to say so. Ends with status 1 when a command failed.
(0.26.1, 2026-12-31: the text before that day fails twice, both `omni skill` with no `omni` on the PATH.)
"""
import json, os, re, shutil, subprocess, sys, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
PATH = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/System/Cryptexes/App/usr/bin:/usr/bin:/bin:/usr/sbin:/sbin"
OMNI = "/Applications/Omni.app/Contents/Helpers/omni"
RUNS = ("ls ", OMNI, "omni ", "mkdir ", "claude mcp add", "codex mcp add", "command -v", "curl -s 127.0.0.1")
HTTP = re.compile(r"127\.0\.0\.1:(\d+)")


def main():
    if len(sys.argv) < 2: sys.exit(__doc__)
    scratch = os.path.abspath(sys.argv[1])
    text = open(sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "..", "..", "site", "omni", "llms.txt"), encoding="utf-8").read()
    if os.path.exists(scratch): sys.exit(f"{scratch} exists; give a new scratch dir")
    if not os.access(OMNI, os.X_OK): sys.exit("no Omni in /Applications")
    home, project = os.path.join(scratch, "home"), os.path.join(scratch, "project")
    for d in (home, project): os.makedirs(d)
    env = {"HOME": os.environ["HOME"], "USER": os.environ.get("USER", ""), "TMPDIR": os.environ.get("TMPDIR", "/tmp"), "PATH": PATH,
           "CLAUDE_CONFIG_DIR": os.path.join(scratch, "claude"), "CODEX_HOME": os.path.join(scratch, "codex")}
    clients = {c: shutil.which(c) for c in ("claude", "codex")}

    def sh(cmd, path=PATH):
        r = subprocess.run(["/bin/zsh", "-f", "-c", cmd], cwd=project, env={**env, "PATH": path}, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=300)
        return r.returncode, r.stdout, r.stderr

    def port_open(port):
        try: urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2).read(); return True
        except Exception: return False

    version = subprocess.run(["defaults", "read", "/Applications/Omni.app/Contents/Info.plist", "CFBundleShortVersionString"],
                             capture_output=True, text=True).stdout.strip()
    print(f"Omni {version}; omni on the PATH: {'yes' if sh('command -v omni')[0] == 0 else 'no'}; "
          f"127.0.0.1:51234: {'answers' if port_open(51234) else 'closed'}\n")

    steps = re.search(r"## Set it up for a user\n(.*?)\n## ", text, re.S)
    if not steps: sys.exit("no 'Set it up for a user' in the text")
    failed = 0
    for line in steps[1].splitlines():
        step = re.match(r"(\d+)\. ", line)
        if not step: continue
        for cmd in re.findall(r"`([^`]+)`", line):
            if not cmd.startswith(RUNS) or "<" in cmd or cmd in (OMNI + " mcp", "omni mcp"): continue
            client = cmd.split()[0] if cmd.split()[0] in clients else None
            if client and not clients[client]:
                print(f"step {step[1]}  $ {cmd}\n        not run: no {client} on this Mac\n"); continue
            path = os.path.dirname(clients[client]) + ":" + PATH if client else PATH
            code, out, err = sh(cmd.replace("~/", home + "/"), path)
            # `command -v` is a question: its status is the answer, not a failure.
            notes, bad = [], code != 0 and not cmd.startswith("command -v")
            wrote = re.search(r">\s*~/(\S+)", cmd)
            if wrote:
                size = os.path.getsize(os.path.join(home, wrote[1])) if os.path.exists(os.path.join(home, wrote[1])) else None
                notes.append(f"left ~/{wrote[1]}: {'nothing' if size is None else str(size) + ' bytes'}"); bad = bad or not size
            if client == "claude" and code == 0:
                trust(os.path.join(env["CLAUDE_CONFIG_DIR"], ".claude.json"), project)
                listed = sh("claude mcp list", path)[1]
                state = next((l.strip() for l in listed.splitlines() if l.startswith("omni:")), "omni: not listed")
                notes.append("claude mcp list: " + state); bad = bad or "Connected" not in state
                sh("claude mcp remove omni", path)
            port = HTTP.search(cmd)
            if port and bad and not port_open(int(port[1])):
                bad = False; notes.append(f"port {port[1]} is closed, as in a new install: not counted")
            # What a failure said; of an answer only its length (a search names the user's files).
            said = (err.strip() or out.strip()).splitlines() if code else []
            print(f"step {step[1]}  $ {cmd}\n        exit {code}" + (f": {said[0][:160]}" if said else f", {len(out.splitlines())} lines" if code == 0 else ""))
            for n in notes: print("        " + n)
            print("        FAILED\n" if bad else "")
            failed += bad
    print(f"{failed} failed")
    sys.exit(1 if failed else 0)


def trust(config, project):
    """A new configuration has trusted no folder, and Claude Code starts no stdio server in one."""
    d = json.load(open(config)) if os.path.exists(config) else {}
    d.setdefault("projects", {}).setdefault(project, {})["hasTrustDialogAccepted"] = True
    json.dump(d, open(config, "w"), indent=2)


if __name__ == "__main__":
    main()
