#!/usr/bin/env nu

# Faxmodem daemon runner, JSON log stream processor, and reply dispatcher.
#
# Tracks incoming SIP caller numbers by call tag (`in-1`, `in-2`, ...),
# converts each received fax via `converter.nu` into `<outbox>/<number>.tif`,
# checks the converter exit code, and queues the reply fax back to `<number>`.

const DEFAULT_CONVERTER = (path self | path dirname | path join "converter.nu")

# Extract the user part from a SIP From header value, e.g.
# `"Dino Fax Test" <sip:82393@voip.eventphone.de>` -> `"82393"`.
# Returns an empty string if the URI has no user part.
export def extract-sip-user [from_header: string]: nothing -> string {
    let parsed = ($from_header | parse --regex 'sips?:(?<user>[^@>;\s]+)@')
    if ($parsed | is-empty) {
        ""
    } else {
        $parsed | first | get user | str trim
    }
}

# Parse a single log line from `faxmodem` into a structured event record,
# or `null` if the line is non-JSON or not relevant to inbound fax tracking.
export def parse-log-line [line: string]: nothing -> any {
    let trimmed = ($line | str trim)
    if not ($trimmed | str starts-with '{') {
        return null
    }

    let entry = (try { $trimmed | from json } catch { null })
    if ($entry == null) {
        return null
    }

    let component = ($entry | get -o component | default "")
    let event = ($entry | get -o event | default "")
    let msg = ($entry | get -o msg | default "")

    # 1. Inbound call answered: capture SIP From user keyed by call tag.
    if $component == "sip" and ($msg | str starts-with "inbound call ") {
        let m = ($msg | parse --regex '^inbound call \d+ from (?<from>.+), answering \(tag=(?<tag>[^\s\)]+) -> (?<file>[^\)]+)\)')
        if not ($m | is-empty) {
            let row = ($m | first)
            return {
                kind: "inbound_call"
                tag: $row.tag
                sip_user: (extract-sip-user $row.from)
                file: $row.file
            }
        }
    }

    # 2. Fax receive finished: capture final file path, result, pages, and T.30 remote_id (TSI).
    if $component == "receive" and $event == "fax received" {
        let m = ($msg | parse --regex 'tag=(?<tag>\S+)\s+file="(?<file>[^"]*)"\s+result="(?<result>[^"]*)"\s+pages=(?<pages>\d+).*remote_id="(?<remote_id>[^"]*)"')
        if not ($m | is-empty) {
            let row = ($m | first)
            return {
                kind: "fax_received"
                tag: $row.tag
                file: $row.file
                result: $row.result
                pages: ($row.pages | into int)
                remote_id: ($row.remote_id | str trim)
            }
        }
    }

    null
}

# Resolve the source fax number: prefer the SIP From user part, falling back
# to the T.30 remote station ID (TSI), or `"unknown"` if neither is present.
export def resolve-source-number [sip_user: string, remote_id: string]: nothing -> string {
    let sip = ($sip_user | str trim)
    let tsi = ($remote_id | str trim)

    if ($sip | is-not-empty) {
        $sip
    } else if ($tsi | is-not-empty) {
        $tsi
    } else {
        "unknown"
    }
}

# Sanitize a phone number for safe use as a filename stem.
export def sanitize-number [number: string]: nothing -> string {
    $number | str trim | str replace --all --regex '[^A-Za-z0-9._+-]' '_'
}

# Pure state transition for a single log line.
# `state` maps `tag -> sip_user`.
# `on_receive` is a closure invoked as `do $on_receive $file $source_number`.
export def handle-line [
    line: string
    state: record
    on_receive: closure
]: nothing -> record {
    let ev = (parse-log-line $line)
    if ($ev == null) {
        return $state
    }

    match $ev.kind {
        "inbound_call" => {
            $state | upsert $ev.tag $ev.sip_user
        }
        "fax_received" => {
            let sip_user = ($state | get -o $ev.tag | default "")
            let next_state = ($state | reject -o $ev.tag)
            let source_number = (resolve-source-number $sip_user $ev.remote_id)

            if ($sip_user | is-not-empty) and ($ev.remote_id | is-not-empty) and ($sip_user != $ev.remote_id) {
                print -e $"[faxmodem] tag=($ev.tag) SIP From '($sip_user)' differs from T.30 TSI '($ev.remote_id)'; using '($source_number)'"
            }

            if $ev.result == "OK" and $ev.pages > 0 {
                try {
                    do $on_receive $ev.file $source_number
                } catch { |err|
                    print -e $"[faxmodem] handler failed for ($ev.file) from ($source_number): ($err.msg)"
                }
            } else {
                print -e $"[faxmodem] skipping tag=($ev.tag) from ($source_number): result='($ev.result)' pages=($ev.pages)"
            }

            $next_state
        }
        _ => $state
    }
}

# Queue/send the converted reply TIFF back to `target_number` via `faxmodem`.
export def send-fax [
    target_number: string
    tiff_path: path
    --workdir: path = "/home/fax"
    --no-direnv
] {
    let workdir_path = ($workdir | path expand)
    print -e $"[faxmodem] sending ($tiff_path) to ($target_number)"

    let res = if $no_direnv {
        cd $workdir_path
        ^faxmodem enqueue $target_number $tiff_path | complete
    } else {
        ^direnv exec $workdir_path faxmodem enqueue $target_number $tiff_path | complete
    }

    if $res.exit_code != 0 {
        print -e $"[faxmodem] failed to enqueue ($tiff_path) to ($target_number) [exit=($res.exit_code)]: ($res.stderr | str trim)"
    } else {
        print -e $"[faxmodem] enqueued ($tiff_path) to ($target_number): ($res.stdout | str trim)"
    }
}

# Run `converter.nu <received_fax> <outbox>/<source_number>.tif`, verify its
# exit code and output file, and then send the reply fax.
export def convert-and-send [
    converter_script: path
    file_path: string
    source_number: string
    --outbox: path = "/home/fax/outbox"
    --workdir: path = "/home/fax"
    --no-direnv
    --async
    --send-fn: closure
] {
    if $source_number == "unknown" or ($source_number | str trim | is-empty) {
        print -e $"[faxmodem] skipping ($file_path): unknown source number"
        return
    }

    let safe_name = (sanitize-number $source_number)
    let outbox_dir = ($outbox | path expand)
    let target_tiff = ($outbox_dir | path join $"($safe_name).tif")

    let run = {||
        mkdir $outbox_dir
        print -e $"[faxmodem] converting ($file_path) -> ($target_tiff)"

        let res = if ($converter_script | str ends-with ".nu") {
            ^nu $converter_script $file_path $target_tiff | complete
        } else {
            ^$converter_script $file_path $target_tiff | complete
        }

        if $res.exit_code != 0 {
            print -e $"[faxmodem] converter failed [exit=($res.exit_code)] for ($file_path): ($res.stderr | str trim)"
            return
        }

        if ($target_tiff | path type) != "file" {
            print -e $"[faxmodem] converter exited 0 but target file is missing: ($target_tiff)"
            return
        }

        if ($send_fn != null) {
            do $send_fn $source_number $target_tiff
        } else {
            send-fax $source_number $target_tiff --workdir $workdir --no-direnv=$no_direnv
        }
    }

    if $async {
        job spawn $run | ignore
    } else {
        do $run
    }
}

# Process a stream of raw `faxmodem` log lines from stdin.
export def process-stream [
    on_receive: closure
    --log-file: path
]: any -> record {
    lines | reduce --fold {} { |line, state|
        if ($log_file != null) {
            $"($line)\n" | save --append $log_file
        }
        handle-line $line $state $on_receive
    }
}

# Run `faxmodem daemon` and stream its stdout/stderr directly into the
# log processor, converting and replying to each successfully received fax.
export def run-daemon [
    --workdir: path = "/home/fax"           # Directory containing .envrc / faxmodem config
    --outbox: path                          # Directory for converted reply TIFFs (default: <workdir>/outbox)
    --converter: path = $DEFAULT_CONVERTER  # Converter script called with <received_fax> <target_tiff>
    --no-direnv                             # Run `faxmodem` directly instead of `direnv exec`
    --log-file: path                        # Optional file to append raw faxmodem output to
    --sync                                  # Run convert+send synchronously instead of in a background job
] {
    let converter_path = ($converter | path expand)
    let workdir_path = ($workdir | path expand)
    let outbox_path = if ($outbox != null) { $outbox | path expand } else { $workdir_path | path join "outbox" }
    let run_async = (not $sync)

    let on_receive = { |file_path, source_number|
        convert-and-send $converter_path $file_path $source_number --outbox $outbox_path --workdir $workdir_path --no-direnv=$no_direnv --async=$run_async
    }

    print -e $"[faxmodem] starting daemon in ($workdir_path) [converter=($converter_path), outbox=($outbox_path)]"

    if $no_direnv {
        cd $workdir_path
        ^faxmodem daemon o+e>| process-stream $on_receive --log-file $log_file | ignore
    } else {
        ^direnv exec $workdir_path faxmodem daemon o+e>| process-stream $on_receive --log-file $log_file | ignore
    }
}

# Run the faxmodem daemon and convert+reply to each received fax.
def main [
    --workdir: path = "/home/fax"           # Directory containing .envrc / faxmodem config
    --outbox: path                          # Directory for converted reply TIFFs (default: <workdir>/outbox)
    --converter: path = $DEFAULT_CONVERTER  # Converter script called with <received_fax> <target_tiff>
    --no-direnv                             # Run `faxmodem` directly without `direnv exec`
    --log-file: path                        # Optional path to also append raw faxmodem logs
    --sync                                  # Run convert+send synchronously instead of background job
] {
    run-daemon --workdir $workdir --outbox $outbox --converter $converter --no-direnv=$no_direnv --log-file $log_file --sync=$sync
}

# Read faxmodem JSON logs from stdin (useful for testing or tailing a log file).
def "main watch" [
    --workdir: path = "/home/fax"           # Directory containing .envrc / faxmodem config
    --outbox: path                          # Directory for converted reply TIFFs (default: <workdir>/outbox)
    --converter: path = $DEFAULT_CONVERTER  # Converter script called with <received_fax> <target_tiff>
    --no-direnv                             # Run `faxmodem` directly without `direnv exec`
    --log-file: path                        # Optional path to also append raw logs
    --async                                 # Run convert+send in a background job
] {
    let converter_path = ($converter | path expand)
    let workdir_path = ($workdir | path expand)
    let outbox_path = if ($outbox != null) { $outbox | path expand } else { $workdir_path | path join "outbox" }

    let on_receive = { |file_path, source_number|
        convert-and-send $converter_path $file_path $source_number --outbox $outbox_path --workdir $workdir_path --no-direnv=$no_direnv --async=$async
    }
    $in | process-stream $on_receive --log-file $log_file | ignore
}
