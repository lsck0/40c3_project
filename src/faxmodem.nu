#!/usr/bin/env nu

# Faxmodem daemon runner, JSON log stream processor, and reply dispatcher.
#
# Tracks incoming SIP caller numbers by call tag (`in-1`, `in-2`, ...),
# converts each received fax via `converter.nu` into `<outbox>/<number>.tif`,
# checks the converter exit code, and queues the reply fax back to `<number>`.
#
# Optional Telegram logging: set `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID`
# (or `TELEGRAM_CHANNEL_ID`) in the environment. If either is unset, Telegram
# logging is disabled and logs go to stdout only. Telegram gets every step: the
# received fax and the reply as images, the OCR text, the repaired LaTeX, errors.
#
# Each number gets one reply per minute, see `FAX_INTERVAL_MIN`.

use error.nu describe-error
use tiff.nu fax-resolution

const DEFAULT_CONVERTER = (path self | path dirname | path join "converter.nu")
const TELEGRAM_MAX_LEN = 4000
const TELEGRAM_CAPTION_MAX_LEN = 1000
const TELEGRAM_ATTEMPT_COUNT_MAX = 6
const TELEGRAM_MIN_INTERVAL = 3200ms # stay under Telegram's 20 msg/min group limit
const TELEGRAM_TEXT_TIMEOUT = 15sec
const TELEGRAM_UPLOAD_TIMEOUT = 45sec
const TELEGRAM_API = "https://api.telegram.org"
const FAX_INTERVAL_MIN = 1min # one fax per number, faster ones are dropped
const DEFAULT_BLOCKLIST = ["10000", "31205550144"]
const PREVIEW_DPI = 100
const PREVIEW_PAGE_COUNT_MAX = 10
const PREVIEW_TIMEOUT_S = 30

# Read Telegram logging configuration from environment variables.
export def telegram-config [--no-telegram]: nothing -> record {
    if $no_telegram {
        return { enabled: false, token: "", chat_id: "" }
    }

    let token = ($env.TELEGRAM_BOT_TOKEN? | default "" | str trim)
    let chat_id = (
        $env.TELEGRAM_CHAT_ID?
        | default ($env.TELEGRAM_CHANNEL_ID? | default "")
        | str trim
    )

    if ($token | is-not-empty) and ($chat_id | is-not-empty) {
        { enabled: true, token: $token, chat_id: $chat_id }
    } else {
        { enabled: false, token: "", chat_id: "" }
    }
}

# Run a request with pacing/retry on 429 rate limits, 5xx, and transient network errors.
# Throws without the url, which contains the bot token.
def telegram-post [request: closure, method: string]: nothing -> nothing {
    for attempt in 1..$TELEGRAM_ATTEMPT_COUNT_MAX {
        let resp = try { do $request } catch { |err|
            error make --unspanned { msg: $"($method) failed: ($err.msg)" }
        }
        let status = ($resp | get -o status)
        if $status == 200 {
            return
        }
        if $attempt == $TELEGRAM_ATTEMPT_COUNT_MAX {
            if $status == null {
                error make --unspanned { msg: $"($method) failed: ($resp | get -o error | default 'network error')" }
            }
            error make --unspanned { msg: $"($method) failed [http=($status)]: ($resp | get -o body.description)" }
        }
        if $status == 429 {
            let retry_after = ($resp | get -o body.parameters.retry_after | default 5 | into int)
            sleep ($"($retry_after + 1)sec" | into duration)
        } else if $status == null or $status >= 500 {
            let backoff = ([$attempt 5] | math min) * 2
            sleep ($"($backoff)sec" | into duration)
        } else {
            error make --unspanned { msg: $"($method) failed [http=($status)]: ($resp | get -o body.description)" }
        }
    }
}

# Send one text message (split into 4000-char chunks) synchronously.
def telegram-send-text-now [tg: record, text: string]: nothing -> nothing {
    let chunks = ($text | split chars | chunks $TELEGRAM_MAX_LEN | each { str join })
    let url = $"($TELEGRAM_API)/bot($tg.token)/sendMessage"
    for chunk in $chunks {
        let payload = { chat_id: $tg.chat_id, text: $chunk, disable_web_page_preview: true }
        telegram-post {
            http post --content-type application/json --max-time $TELEGRAM_TEXT_TIMEOUT --allow-errors --full $url $payload
        } "sendMessage"
    }
}

# Upload one file to Telegram synchronously. Throws on failure.
def telegram-upload [tg: record, method: string, field: string, path: string, caption: string]: nothing -> nothing {
    let safe_caption = if ($caption | str length) > $TELEGRAM_CAPTION_MAX_LEN {
        $"($caption | str substring 0..<$TELEGRAM_CAPTION_MAX_LEN)..."
    } else {
        $caption
    }
    let payload = { chat_id: $tg.chat_id, caption: $safe_caption } | insert $field (open --raw $path | into binary)
    telegram-post {
        (
            http post
                --content-type multipart/form-data
                --max-time $TELEGRAM_UPLOAD_TIMEOUT
                --allow-errors
                --full
                $"($TELEGRAM_API)/bot($tg.token)/($method)"
                $payload
        )
    } $method
}

# Start a single serialized, rate-paced background worker for all Telegram API calls.
# Avoids concurrent bursts hitting Telegram's 20 msg/min group limit.
export def start-telegram-worker [tg: record]: nothing -> record {
    if not ($tg.enabled? | default false) {
        return $tg
    }

    let worker = (job spawn {
        mut last_sent = ((date now) - $TELEGRAM_MIN_INTERVAL)
        loop {
            let item = (job recv)
            if $item.kind == "stop" {
                break
            }
            let elapsed = ((date now) - $last_sent)
            if $elapsed < $TELEGRAM_MIN_INTERVAL {
                sleep ($TELEGRAM_MIN_INTERVAL - $elapsed)
            }
            try {
                match $item.kind {
                    "text" => {
                        telegram-send-text-now $tg $item.text
                    }
                    "upload" => {
                        telegram-upload $tg $item.method $item.field $item.path $item.caption
                    }
                }
            } catch { |err|
                # Never re-enqueue to Telegram on a Telegram failure (prevents 429 feedback loops).
                let ts = (date now | format date "%Y-%m-%dT%H:%M:%SZ")
                print $"[($ts)] [WARN] telegram ($item.kind) failed: ($err.msg)"
            }
            $last_sent = (date now)
            if ($item.cleanup_dir? != null) {
                try { rm --recursive --force $item.cleanup_dir } catch { }
            }
        }
    })

    $tg | upsert worker $worker
}

# Send a plain-text message to Telegram via Bot API `sendMessage`.
# Never throws and never logs the bot token.
export def send-telegram [
    tg: record
    text: string
    --sync
] {
    if not ($tg.enabled? | default false) {
        return
    }

    if (not $sync) and ($tg.worker? != null) {
        let chunks = ($text | split chars | chunks $TELEGRAM_MAX_LEN | each { str join })
        for chunk in $chunks {
            { kind: "text", text: $chunk } | job send $tg.worker
        }
        return
    }

    # only the bare message is logged, the details can contain the url and with it the bot token
    let post_logged = {||
        try { telegram-send-text-now $tg $text } catch { |err|
            let ts = (date now | format date "%Y-%m-%dT%H:%M:%SZ")
            print $"[($ts)] [WARN] telegram send failed: ($err.msg)"
        }
    }

    if $sync {
        do $post_logged
    } else {
        job spawn $post_logged | ignore
    }
}

# Render the pages of a TIFF as PNGs, because Telegram shows no preview for a TIFF.
# tesseract wraps the TIFF in a PDF: ghostscript cannot read a TIFF, and the converter needs both anyway.
def tiff-to-pngs [tiff_path: string, folder: string]: nothing -> list<string> {
    let pdf = (^timeout $PREVIEW_TIMEOUT_S tesseract $tiff_path $"($folder)/preview" pdf | complete)
    if $pdf.exit_code != 0 {
        error make --unspanned { msg: $"tesseract failed [exit=($pdf.exit_code)]: ($pdf.stderr | str trim)" }
    }
    let png = (
        ^timeout $PREVIEW_TIMEOUT_S gs -q -dSAFER -dBATCH -dNOPAUSE -sDEVICE=pnggray -dTextAlphaBits=4 -dGraphicsAlphaBits=4
            (fax-resolution $"($folder)/preview.pdf" $PREVIEW_DPI) $"-dLastPage=($PREVIEW_PAGE_COUNT_MAX)"
            $"-sOutputFile=($folder)/page-%02d.png" $"($folder)/preview.pdf"
        | complete
    )
    if $png.exit_code != 0 {
        error make --unspanned { msg: $"gs failed [exit=($png.exit_code)]: ($png.stderr)($png.stdout)" }
    }
    let pages = (glob $"($folder)/page-*.png" | sort)
    if ($pages | is-empty) {
        error make --unspanned { msg: "gs rendered no pages" }
    }
    $pages
}

# Show a fax TIFF in the Telegram log as images, or as the raw file if it cannot be rendered.
# Never throws: a failed preview must not stop the reply.
export def send-telegram-tiff [
    tg: record
    tiff_path: string
    caption: string
    --sync
] {
    if not ($tg.enabled? | default false) {
        return
    }

    try {
        # copied first, because the next fax from the same number overwrites the reply
        let folder = (mktemp --directory)
        let copy = $"($folder)/fax.tif"
        try { open --raw $tiff_path | save --raw $copy } catch { |err|
            rm --recursive --force $folder
            error make --unspanned { msg: (describe-error $err) }
        }

        let send = {||
            let pages = try {
                tiff-to-pngs $copy $folder
            } catch { |err|
                log-msg warn $"no preview for ($tiff_path), sending raw file: (describe-error $err)" --telegram $tg
                null
            }

            if ($pages != null) {
                let total = ($pages | length)
                for page in ($pages | enumerate) {
                    let is_last = (($page.index + 1) == $total)
                    let cap = $"($caption) [page ($page.index + 1)/($total)]"
                    if (not $sync) and ($tg.worker? != null) {
                        let cleanup = if $is_last { $folder } else { null }
                        { kind: "upload", method: "sendPhoto", field: "photo", path: $page.item, caption: $cap, cleanup_dir: $cleanup } | job send $tg.worker
                    } else {
                        try { telegram-upload $tg sendPhoto photo $page.item $cap } catch { |err|
                            log-msg warn $"telegram photo upload failed for ($tiff_path): ($err.msg)" --telegram $tg
                        }
                        if $is_last {
                            try { rm --recursive --force $folder } catch { }
                        }
                    }
                }
            } else {
                if (not $sync) and ($tg.worker? != null) {
                    { kind: "upload", method: "sendDocument", field: "document", path: $copy, caption: $caption, cleanup_dir: $folder } | job send $tg.worker
                } else {
                    try { telegram-upload $tg sendDocument document $copy $caption } catch { |err|
                        log-msg warn $"telegram document upload failed for ($tiff_path): ($err.msg)" --telegram $tg
                    }
                    try { rm --recursive --force $folder } catch { }
                }
            }
        }

        if $sync { do $send } else { job spawn $send | ignore }
    } catch { |err|
        log-msg warn $"telegram preview failed for ($tiff_path): (describe-error $err)" --telegram $tg --notify
    }
}

# Log a timestamped message to stdout, and optionally forward to Telegram.
export def log-msg [
    level: string
    message: string
    --telegram: record = { enabled: false, token: "", chat_id: "" }
    --notify
    --sync-telegram
] {
    let ts = (date now | format date "%Y-%m-%dT%H:%M:%SZ")
    let lvl = ($level | str uppercase)
    let line = $"[($ts)] [($lvl)] ($message)"
    print $line

    if $notify and ($telegram.enabled? | default false) {
        send-telegram $telegram $line --sync=$sync_telegram
    }
}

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

# Parse a single log line from `faxmodem` into a structured event record.
export def parse-log-line [line: string]: nothing -> any {
    let trimmed = ($line | str trim)
    if ($trimmed | is-empty) {
        return null
    }

    if not ($trimmed | str starts-with '{') {
        return { kind: "raw", msg: $trimmed }
    }

    let entry = (try { $trimmed | from json } catch { null })
    if ($entry == null) {
        return { kind: "raw", msg: $trimmed }
    }

    let level = ($entry | get -o level | default "")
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
                from: $row.from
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
            let dur_match = ($msg | parse --regex 'duration_ms=(?<duration_ms>\d+)')
            let duration_ms = if ($dur_match | is-empty) { 0 } else { $dur_match | first | get duration_ms | into int }
            return {
                kind: "fax_received"
                tag: $row.tag
                file: $row.file
                result: $row.result
                pages: ($row.pages | into int)
                remote_id: ($row.remote_id | str trim)
                duration_ms: $duration_ms
            }
        }
    }

    # 3. Outbound fax call finished.
    if $component == "send" and $event == "call finished" {
        return {
            kind: "send_finished"
            level: $level
            msg: $msg
        }
    }

    # 4. Spool lifecycle events (job started / requeued / failed / done).
    if $component == "spool" and ($event | is-not-empty) {
        return {
            kind: "spool_event"
            level: $level
            event: $event
            msg: $msg
        }
    }

    # 5. Everything else, except the noisy sip.stack scanner packet drops.
    if $component != "sip.stack" and ($msg | is-not-empty) {
        return {
            kind: "daemon_log"
            level: (if ($level | is-not-empty) { $level } else { "info" })
            component: $component
            msg: $msg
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

# Normalize a phone number for blocklist matching (trim whitespace and leading '+').
def normalize-number [number: string]: nothing -> string {
    $number | str trim | str trim --left --char '+'
}

# Return the active blocklist (DEFAULT_BLOCKLIST plus any comma-separated numbers in FAXMODEM_BLOCKLIST).
export def active-blocklist []: nothing -> list<string> {
    let extra = (
        $env.FAXMODEM_BLOCKLIST?
        | default ""
        | split row ","
        | each { normalize-number $in }
        | where { is-not-empty }
    )
    ($DEFAULT_BLOCKLIST | each { normalize-number $in }) ++ $extra | uniq
}

# Check whether a number is on the blocklist.
export def is-blocked [number: string, blocklist?: list<string>]: nothing -> bool {
    let norm = (normalize-number $number)
    if ($norm | is-empty) {
        return false
    }
    let list = if ($blocklist != null) { $blocklist } else { active-blocklist }
    $norm in $list
}

# Pure state transition for a single log line.
# `state` maps `tag -> sip_user`, and under `accepted_at` the time of the last fax of each number.
# `on_receive` is a closure invoked as `do $on_receive $file $source_number`.
export def handle-line [
    line: string
    state: record
    on_receive: closure
    --telegram: record = { enabled: false, token: "", chat_id: "" }
]: nothing -> record {
    let ev = (parse-log-line $line)
    if ($ev == null) {
        return $state
    }

    match $ev.kind {
        "inbound_call" => {
            let from_label = if ($ev.sip_user | is-not-empty) { $ev.sip_user } else { "unknown" }
            log-msg info $"inbound call tag=($ev.tag) from=($from_label) file=($ev.file)" --telegram $telegram --notify
            $state | upsert $ev.tag $ev.sip_user
        }
        "fax_received" => {
            let sip_user = ($state | get -o $ev.tag | default "")
            let next_state = ($state | reject -o $ev.tag)
            let source_number = (resolve-source-number $sip_user $ev.remote_id)

            if ($sip_user | is-not-empty) and ($ev.remote_id | is-not-empty) and ($sip_user != $ev.remote_id) {
                log-msg warn $"tag=($ev.tag) SIP From '($sip_user)' differs from T.30 TSI '($ev.remote_id)'; using '($source_number)'" --telegram $telegram --notify
            }

            let blocklist = (active-blocklist)
            if (is-blocked $source_number $blocklist) or (is-blocked $sip_user $blocklist) or (is-blocked $ev.remote_id $blocklist) {
                log-msg warn $"blocklist: dropping fax tag=($ev.tag) from=($source_number) file=($ev.file)" --telegram $telegram --notify
                return $next_state
            }

            let now = (date now)
            # only the numbers inside the interval are kept, so the record stays small
            let accepted_at = (
                $state | get -o accepted_at | default {}
                | transpose number time | where { |row| $now - $row.time < $FAX_INTERVAL_MIN }
                | reduce --fold {} { |row, kept| $kept | insert $row.number $row.time }
            )
            let last_fax = ($accepted_at | get -o $source_number)

            if $ev.result == "OK" and $ev.pages > 0 and $last_fax != null {
                log-msg warn $"rate limit: dropping fax tag=($ev.tag) from=($source_number) pages=($ev.pages), the last one came ($now - $last_fax) ago file=($ev.file)" --telegram $telegram --notify
                return ($next_state | upsert accepted_at $accepted_at)
            }

            if $ev.result == "OK" and $ev.pages > 0 {
                log-msg info $"fax received tag=($ev.tag) from=($source_number) pages=($ev.pages) duration=($ev.duration_ms)ms file=($ev.file)" --telegram $telegram --notify
                try {
                    do $on_receive $ev.file $source_number
                } catch { |err|
                    log-msg error $"handler failed for ($ev.file) from ($source_number): (describe-error $err)" --telegram $telegram --notify
                }
                return ($next_state | upsert accepted_at ($accepted_at | upsert $source_number $now))
            }
            log-msg warn $"skipping fax tag=($ev.tag) from=($source_number): result='($ev.result)' pages=($ev.pages)" --telegram $telegram --notify

            $next_state | upsert accepted_at $accepted_at
        }
        "send_finished" => {
            let lvl = if $ev.level == "error" { "error" } else { "info" }
            log-msg $lvl $"outbound fax finished: ($ev.msg)" --telegram $telegram --notify
            $state
        }
        "spool_event" => {
            let lvl = if ($ev.level | is-not-empty) { $ev.level } else { "info" }
            log-msg $lvl $"spool ($ev.event): ($ev.msg)" --telegram $telegram --notify
            $state
        }
        "daemon_log" => {
            log-msg $ev.level $"[($ev.component)] ($ev.msg)" --telegram $telegram --notify
            $state
        }
        "raw" => {
            log-msg info $"[daemon] ($ev.msg)" --telegram $telegram --notify
            $state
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
    --telegram: record = { enabled: false, token: "", chat_id: "" }
] {
    let workdir_path = ($workdir | path expand)
    log-msg info $"enqueueing reply ($tiff_path) -> ($target_number)" --telegram $telegram --notify

    let res = if $no_direnv {
        cd $workdir_path
        ^faxmodem enqueue $target_number $tiff_path | complete
    } else {
        ^direnv exec $workdir_path faxmodem enqueue $target_number $tiff_path | complete
    }

    if $res.exit_code != 0 {
        let details = ([$res.stderr, $res.stdout] | each { str trim } | where { is-not-empty } | str join " | ")
        log-msg error $"failed to enqueue ($tiff_path) to ($target_number) [exit=($res.exit_code)]: ($details)" --telegram $telegram --notify
    } else {
        log-msg info $"enqueued reply to ($target_number): ($res.stdout | str trim)" --telegram $telegram --notify
    }
}

# Run `converter.nu <received_fax> <outbox>/<source_number>.tif`, verify its
# exit code and output file, and then send the reply fax.
export def convert-and-send [
    converter_script: path
    file_path: string
    source_number: string
    --outbox: path = "/home/fax/outbox"
    --failed-dir: path = "/home/fax/failed-latex"
    --workdir: path = "/home/fax"
    --no-direnv
    --async
    --telegram: record = { enabled: false, token: "", chat_id: "" }
    --send-fn: closure
] {
    if (is-blocked $source_number) {
        log-msg warn $"blocklist: skipping ($file_path) from ($source_number)" --telegram $telegram --notify
        return
    }

    send-telegram-tiff $telegram $file_path $"received from ($source_number)" --sync=(not $async)

    if $source_number == "unknown" or ($source_number | str trim | is-empty) {
        log-msg warn $"skipping ($file_path): unknown source number" --telegram $telegram --notify
        return
    }

    # the caller chooses this text, and a leading dash would make it an option of faxmodem
    if $source_number !~ '^[A-Za-z0-9+]' {
        log-msg warn $"skipping ($file_path): invalid source number '($source_number)'" --telegram $telegram --notify
        return
    }

    let safe_name = (sanitize-number $source_number)
    let outbox_dir = ($outbox | path expand)
    let failed_path = ($failed_dir | path expand)
    let target_tiff = ($outbox_dir | path join $"($safe_name).tif")

    let run = {||
        mkdir $outbox_dir
        let started = (date now)
        log-msg info $"converting ($file_path) -> ($target_tiff) [from=($source_number)]" --telegram $telegram --notify

        let res = if ($converter_script | str ends-with ".nu") {
            with-env { FAXMODEM_FAILED_DIR: $failed_path } {
                ^nu $converter_script $file_path $target_tiff | complete
            }
        } else {
            with-env { FAXMODEM_FAILED_DIR: $failed_path } {
                ^$converter_script $file_path $target_tiff | complete
            }
        }

        let elapsed = ((date now) - $started)

        # the converter ends each note with a form feed, a crash message comes last without one
        let notes = ($res.stderr | split row (char --integer 12) | each { str trim })
        let body_notes = ($notes | drop 1 | where { is-not-empty })
        if ($body_notes | is-not-empty) {
            for note in $body_notes {
                log-msg info $"[from=($source_number)] ($note)" --telegram $telegram
            }
            # Batch all converter notes into one Telegram message to avoid group rate limits.
            let sep = "\n---\n"
            let combined = $"[from=($source_number)]\n($body_notes | str join $sep)"
            send-telegram $telegram $combined --sync=(not $async)
        }

        if $res.exit_code != 0 {
            let details = ([($notes | last), $res.stdout] | each { str trim } | where { is-not-empty } | str join "\n")
            log-msg error $"converter failed [exit=($res.exit_code), elapsed=($elapsed)] for ($file_path) [from=($source_number)]: ($details)" --telegram $telegram --notify
            if ($file_path | path type) == "file" {
                try {
                    mkdir $failed_path
                    let ts = (date now | format date "%Y%m%dT%H%M%S%3fZ")
                    let stem = ($file_path | path parse | get stem | str replace --all --regex '[^A-Za-z0-9._+-]' '_')
                    let base = ($failed_path | path join $"($ts)-($stem)-crash")
                    open --raw $file_path | save --raw --force $"($base).tif"
                    $details | save --force $"($base).crash.txt"
                    log-msg info $"archived crashed fax for testing: ($base).tif" --telegram $telegram --notify
                } catch { |arch_err|
                    log-msg warn $"cannot archive crashed fax: (describe-error $arch_err)" --telegram $telegram
                }
            }
            return
        }

        if ($target_tiff | path type) != "file" {
            log-msg error $"converter exited 0 [elapsed=($elapsed)] but target file is missing: ($target_tiff)" --telegram $telegram --notify
            return
        }

        let size = (ls $target_tiff | first | get size)
        if ($notes | last | is-not-empty) {
            log-msg warn $"converter output for ($file_path): ($notes | last)" --telegram $telegram --notify
        }
        log-msg info $"converted ($file_path) -> ($target_tiff) [size=($size), elapsed=($elapsed)]" --telegram $telegram --notify

        send-telegram-tiff $telegram $target_tiff $"reply to ($source_number)" --sync=(not $async)

        if ($send_fn != null) {
            do $send_fn $source_number $target_tiff
        } else {
            send-fax $source_number $target_tiff --workdir $workdir --no-direnv=$no_direnv --telegram $telegram
        }
    }

    # a background job has no caller, so its errors are logged here or lost
    let run_logged = {||
        try { do $run } catch { |err|
            log-msg error $"reply failed for ($file_path) [from=($source_number)]: (describe-error $err)" --telegram $telegram --notify
        }
    }

    if $async {
        job spawn $run_logged | ignore
    } else {
        do $run_logged
    }
}

# Process a stream of raw `faxmodem` log lines from stdin.
export def process-stream [
    on_receive: closure
    --log-file: path
    --telegram: record = { enabled: false, token: "", chat_id: "" }
]: any -> record {
    lines | reduce --fold {} { |line, state|
        if ($log_file != null) {
            try { $"($line)\n" | save --append $log_file } catch { |err|
                log-msg warn $"cannot write ($log_file): (describe-error $err)"
            }
        }
        try {
            handle-line $line $state $on_receive --telegram $telegram
        } catch { |err|
            log-msg error $"cannot handle log line '($line)': (describe-error $err)" --telegram $telegram --notify
            $state
        }
    }
}

# Fail at startup instead of at the first fax when a path is wrong.
def check-paths [converter_path: string, workdir_path: string, telegram: record]: nothing -> nothing {
    let problems = [
        (if not ($converter_path | path exists) { $"converter not found: ($converter_path)" })
        (if not ($workdir_path | path exists) { $"workdir not found: ($workdir_path)" })
    ] | compact
    if ($problems | is-not-empty) {
        let msg = ($problems | str join ", ")
        log-msg error $msg --telegram $telegram --notify --sync-telegram
        error make --unspanned { msg: $msg }
    }
}

# Run `faxmodem daemon` and stream its stdout/stderr directly into the
# log processor, converting and replying to each successfully received fax.
export def run-daemon [
    --workdir: path = "/home/fax"           # Directory containing .envrc / faxmodem config
    --outbox: path                          # Directory for converted reply TIFFs (default: <workdir>/outbox)
    --failed-dir: path                      # Directory to archive failed faxes (default: <workdir>/failed-latex)
    --converter: path = $DEFAULT_CONVERTER  # Converter script called with <received_fax> <target_tiff>
    --no-direnv                             # Run `faxmodem` directly instead of `direnv exec`
    --no-telegram                           # Disable Telegram logging even if env vars are set
    --log-file: path                        # Optional file to append raw faxmodem output to
    --sync                                  # Run convert+send synchronously instead of in a background job
] {
    let converter_path = ($converter | path expand)
    let workdir_path = ($workdir | path expand)
    let outbox_path = if ($outbox != null) { $outbox | path expand } else { $workdir_path | path join "outbox" }
    let failed_path = if ($failed_dir != null) { $failed_dir | path expand } else { $workdir_path | path join "failed-latex" }
    let run_async = (not $sync)
    let tg = (telegram-config --no-telegram=$no_telegram | start-telegram-worker $in)

    let tg_status = if $tg.enabled { $"enabled [chat_id=($tg.chat_id)]" } else { "disabled" }
    log-msg info $"starting daemon in ($workdir_path) [converter=($converter_path), outbox=($outbox_path), failed=($failed_path), telegram=($tg_status)]" --telegram $tg --notify
    check-paths $converter_path $workdir_path $tg

    let on_receive = { |file_path, source_number|
        convert-and-send $converter_path $file_path $source_number --outbox $outbox_path --failed-dir $failed_path --workdir $workdir_path --no-direnv=$no_direnv --async=$run_async --telegram $tg
    }

    try {
        if $no_direnv {
            cd $workdir_path
            ^faxmodem daemon o+e>| process-stream $on_receive --log-file $log_file --telegram $tg | ignore
        } else {
            ^direnv exec $workdir_path faxmodem daemon o+e>| process-stream $on_receive --log-file $log_file --telegram $tg | ignore
        }
    } catch { |err|
        let msg = $"faxmodem daemon failed: (describe-error $err)"
        log-msg error $msg --telegram $tg --notify --sync-telegram
        error make --unspanned { msg: $msg }
    }

    log-msg error "faxmodem daemon process exited" --telegram $tg --notify --sync-telegram
}

# Run the faxmodem daemon and convert+reply to each received fax.
# Set TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID (or TELEGRAM_CHANNEL_ID) to enable Telegram logging.
def main [
    --workdir: path = "/home/fax"           # Directory containing .envrc / faxmodem config
    --outbox: path                          # Directory for converted reply TIFFs (default: <workdir>/outbox)
    --failed-dir: path                      # Directory to archive failed faxes (default: <workdir>/failed-latex)
    --converter: path = $DEFAULT_CONVERTER  # Converter script called with <received_fax> <target_tiff>
    --no-direnv                             # Run `faxmodem` directly without `direnv exec`
    --no-telegram                           # Disable Telegram logging even if env vars are set
    --log-file: path                        # Optional path to also append raw faxmodem logs
    --sync                                  # Run convert+send synchronously instead of background job
] {
    run-daemon --workdir $workdir --outbox $outbox --failed-dir $failed_dir --converter $converter --no-direnv=$no_direnv --no-telegram=$no_telegram --log-file $log_file --sync=$sync
}

# Read faxmodem JSON logs from stdin (useful for testing or tailing a log file).
# Needs `nu --stdin faxmodem.nu watch`, nu does not pass stdin to a script otherwise.
def "main watch" [
    --workdir: path = "/home/fax"           # Directory containing .envrc / faxmodem config
    --outbox: path                          # Directory for converted reply TIFFs (default: <workdir>/outbox)
    --failed-dir: path                      # Directory to archive failed faxes (default: <workdir>/failed-latex)
    --converter: path = $DEFAULT_CONVERTER  # Converter script called with <received_fax> <target_tiff>
    --no-direnv                             # Run `faxmodem` directly without `direnv exec`
    --no-telegram                           # Disable Telegram logging even if env vars are set
    --log-file: path                        # Optional path to also append raw logs
    --async                                 # Run convert+send in a background job
] {
    let converter_path = ($converter | path expand)
    let workdir_path = ($workdir | path expand)
    let outbox_path = if ($outbox != null) { $outbox | path expand } else { $workdir_path | path join "outbox" }
    let failed_path = if ($failed_dir != null) { $failed_dir | path expand } else { $workdir_path | path join "failed-latex" }
    let tg = (telegram-config --no-telegram=$no_telegram | start-telegram-worker $in)
    check-paths $converter_path $workdir_path $tg

    let on_receive = { |file_path, source_number|
        convert-and-send $converter_path $file_path $source_number --outbox $outbox_path --failed-dir $failed_path --workdir $workdir_path --no-direnv=$no_direnv --async=$async --telegram $tg
    }
    $in | process-stream $on_receive --log-file $log_file --telegram $tg | ignore
}
