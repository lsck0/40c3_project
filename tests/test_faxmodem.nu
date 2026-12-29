#!/usr/bin/env nu

# Automated tests for faxmodem log parsing, rate limiting, reply validation,
# Telegram config, and converter dispatch + crash archiving.

use std/assert
use ../src/faxmodem.nu

def main [] {
    test-telegram-config
    test-parse-and-stream-with-rate-limit
    test-fallback-and-mismatch
    test-convert-and-send-success
    test-convert-and-send-failure-archives-fax
    test-invalid-source-number-rejected
    test-blocklist
    print "All faxmodem tests passed!"
}

def test-telegram-config [] {
    let disabled = (with-env { TELEGRAM_BOT_TOKEN: null, TELEGRAM_CHAT_ID: null, TELEGRAM_CHANNEL_ID: null } {
        faxmodem telegram-config
    })
    assert equal $disabled.enabled false

    let with_chat = (with-env { TELEGRAM_BOT_TOKEN: "123:abc", TELEGRAM_CHAT_ID: "-100999", TELEGRAM_CHANNEL_ID: null } {
        faxmodem telegram-config
    })
    assert equal $with_chat.enabled true
    assert equal $with_chat.chat_id "-100999"

    let with_channel = (with-env { TELEGRAM_BOT_TOKEN: "123:abc", TELEGRAM_CHAT_ID: null, TELEGRAM_CHANNEL_ID: "-100888" } {
        faxmodem telegram-config
    })
    assert equal $with_channel.enabled true
    assert equal $with_channel.chat_id "-100888"

    let forced_off = (with-env { TELEGRAM_BOT_TOKEN: "123:abc", TELEGRAM_CHAT_ID: "-100999" } {
        faxmodem telegram-config --no-telegram
    })
    assert equal $forced_off.enabled false
}

def test-parse-and-stream-with-rate-limit [] {
    let sample_log = [
        'direnv: loading ~/.envrc'
        '{"ts":"2026-12-28T17:23:00.700Z","level":"info","component":"faxmodem","msg":"faxmodem 0.1.0 starting (Release build, spandsp 0.0.6, pjproject 2.17)"}'
        '{"ts":"2026-12-28T17:23:37.835Z","level":"info","component":"sip","msg":"inbound call 0 from \"FaX laTEX - fax some LaTeX src, get back a compiled doc.\" <sip:39839@voip.eventphone.de>, answering (tag=in-1 -> /home/fax/inbox/fax-20261228T172337835Z-in-1.tif)"}'
        '{"ts":"2026-12-28T17:24:05.193Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-1 file=\"/home/fax/inbox/fax-20261228T172337835Z-in-1.tif\" result=\"OK\" pages=2 bit_rate=9600 v34=no ecm=yes remote_id=\"39839\" sip_status=200 duration_ms=27357"}'
        '{"ts":"2026-12-28T17:27:20.747Z","level":"info","component":"sip","msg":"inbound call 1 from \"Dino Fax Test\" <sip:82393@voip.eventphone.de>, answering (tag=in-2 -> /home/fax/inbox/fax-20261228T172720747Z-in-2.tif)"}'
        '{"ts":"2026-12-28T17:27:40.750Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-2 file=\"/home/fax/inbox/fax-20261228T172720747Z-in-2.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"82393\" sip_status=200 duration_ms=20002"}'
        # Second immediate fax from 82393 should be dropped by 1-minute rate limit
        '{"ts":"2026-12-28T17:27:45.000Z","level":"info","component":"sip","msg":"inbound call 2 from \"Dino Fax Test\" <sip:82393@voip.eventphone.de>, answering (tag=in-3 -> /home/fax/inbox/fax-20261228T172745000Z-in-3.tif)"}'
        '{"ts":"2026-12-28T17:27:59.000Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-3 file=\"/home/fax/inbox/fax-20261228T172745000Z-in-3.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"82393\" sip_status=200 duration_ms=14000"}'
        '{"ts":"2026-12-28T17:46:22.968Z","level":"error","component":"send","event":"call finished","msg":"tag=job-1 to=\"39839\" sip_status=486 sip_reason=\"Busy Here\" connected=no result=\"in progress\" pages=0"}'
        '{"ts":"2026-12-28T17:46:22.973Z","level":"warn","component":"spool","event":"job requeued","msg":"job=job-1 attempt=1/3 exit=5 reason=\"in progress\" retry_in_s=60"}'
        '{"ts":"2026-12-28T17:52:00.512Z","level":"info","component":"sip","msg":"inbound call 1 from \"FaX laTEX - fax some LaTeX src, get back a compiled doc.\" <sip:39839@voip.eventphone.de>, answering (tag=in-4 -> /home/fax/inbox/fax-20261228T175200512Z-in-4.tif)"}'
        '{"ts":"2026-12-28T17:52:40.297Z","level":"error","component":"receive","event":"fax received","msg":"tag=in-4 file=\"/home/fax/inbox/fax-20261228T175200512Z-in-4.tif\" result=\"Unexpected DCN while waiting for DCS or DIS\" pages=0 bit_rate=9600 v34=no ecm=yes remote_id=\"39839\" sip_status=200 duration_ms=39784"}'
        '{"ts":"2026-12-28T17:59:17.623Z","level":"info","component":"sip","msg":"inbound call 2 from \"sipvicious\" <sip:100@1.1.1.1>, answering (tag=in-5 -> /home/fax/inbox/fax-20261228T175917623Z-in-5.tif)"}'
        '{"ts":"2026-12-28T18:00:21.689Z","level":"error","component":"receive","event":"fax received","msg":"tag=in-5 file=\"/home/fax/inbox/fax-20261228T175917623Z-in-5.tif\" result=\"Timed out waiting for initial communication\" pages=0 bit_rate=14400 v34=no ecm=no remote_id=\"\" sip_status=408 duration_ms=64066"}'
    ]

    let out_file = (mktemp --suffix .jsonl)
    let final_state = (
        $sample_log
        | str join "\n"
        | faxmodem process-stream { |file, num|
            $"({file: $file, num: $num} | to json --raw)\n" | save --append $out_file
        }
    )

    let received = (open $out_file | lines | each { |l| $l | from json })
    rm $out_file

    assert equal ($received | length) 2
    assert equal ($received | get 0) {
        file: "/home/fax/inbox/fax-20261228T172337835Z-in-1.tif"
        num: "39839"
    }
    assert equal ($received | get 1) {
        file: "/home/fax/inbox/fax-20261228T172720747Z-in-2.tif"
        num: "82393"
    }
    # All call tags are cleaned up; only accepted_at remains
    assert equal ($final_state | reject -o accepted_at) {}
}

def test-fallback-and-mismatch [] {
    let lines = [
        '{"ts":"2026-12-28T18:10:00.000Z","level":"info","component":"sip","msg":"inbound call 3 from <sip:voip.eventphone.de>, answering (tag=in-6 -> /home/fax/inbox/fax-in-6.tif)"}'
        '{"ts":"2026-12-28T18:10:20.000Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-6 file=\"/home/fax/inbox/fax-in-6.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"44556\" sip_status=200 duration_ms=20000"}'
        '{"ts":"2026-12-28T18:11:00.000Z","level":"info","component":"sip","msg":"inbound call 4 from <sip:11111@voip.eventphone.de>, answering (tag=in-7 -> /home/fax/inbox/fax-in-7.tif)"}'
        '{"ts":"2026-12-28T18:11:20.000Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-7 file=\"/home/fax/inbox/fax-in-7.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"99999\" sip_status=200 duration_ms=20000"}'
        '{"ts":"2026-12-28T18:12:00.000Z","level":"info","component":"sip","msg":"inbound call 5 from <sip:voip.eventphone.de>, answering (tag=in-8 -> /home/fax/inbox/fax-in-8.tif)"}'
        '{"ts":"2026-12-28T18:12:20.000Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-8 file=\"/home/fax/inbox/fax-in-8.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"\" sip_status=200 duration_ms=20000"}'
    ]

    let out_file = (mktemp --suffix .jsonl)
    $lines | str join "\n" | faxmodem process-stream { |file, num|
        $"({file: $file, num: $num} | to json --raw)\n" | save --append $out_file
    } | ignore

    let received = (open $out_file | lines | each { |l| $l | from json })
    rm $out_file

    assert equal ($received | get 0 | get num) "44556"
    assert equal ($received | get 1 | get num) "11111"
    assert equal ($received | get 2 | get num) "unknown"
}

def test-convert-and-send-success [] {
    let tmp = (mktemp --directory)
    let fake_converter = ($tmp | path join "ok_converter.nu")
    let outbox = ($tmp | path join "outbox")
    let failed_dir = ($tmp | path join "failed")
    let sent_log = ($tmp | path join "sent.jsonl")

    'def main [input: string, output: string] { $"converted:($input):($env.FAXMODEM_FAILED_DIR)" | save --force $output }' | save $fake_converter

    faxmodem convert-and-send $fake_converter "/home/fax/inbox/fax-in-3.tif" "82393" --outbox $outbox --failed-dir $failed_dir --send-fn { |num, tiff|
        $"({num: $num, tiff: $tiff} | to json --raw)\n" | save --append $sent_log
    }

    let sent = (open $sent_log | lines | each { |l| $l | from json })
    assert equal ($sent | length) 1
    assert equal ($sent | get 0 | get num) "82393"
    assert equal ($sent | get 0 | get tiff) ($outbox | path join "82393.tif")
    assert equal (open ($outbox | path join "82393.tif")) $"converted:/home/fax/inbox/fax-in-3.tif:($failed_dir)"

    rm --recursive --force $tmp
}

def test-convert-and-send-failure-archives-fax [] {
    let tmp = (mktemp --directory)
    let fake_converter = ($tmp | path join "fail_converter.nu")
    let outbox = ($tmp | path join "outbox")
    let failed_dir = ($tmp | path join "failed")
    let sent_log = ($tmp | path join "sent.jsonl")

    'def main [input: string, output: string] { error make --unspanned { msg: "boom" } }' | save $fake_converter

    faxmodem convert-and-send $fake_converter "test/inputA.tiff" "82393" --outbox $outbox --failed-dir $failed_dir --send-fn { |num, tiff|
        $"({num: $num, tiff: $tiff} | to json --raw)\n" | save --append $sent_log
    }

    # Must NOT have sent anything when converter exits non-zero
    assert equal ($sent_log | path exists) false
    # Must have archived the original fax and crash log into failed_dir
    let archived_tifs = (glob ($failed_dir | path join "*-crash.tif"))
    let archived_logs = (glob ($failed_dir | path join "*-crash.crash.txt"))
    assert equal ($archived_tifs | length) 1
    assert equal ($archived_logs | length) 1
    assert equal (open --raw ($archived_tifs | first)) (open --raw "test/inputA.tiff")

    rm --recursive --force $tmp
}

def test-invalid-source-number-rejected [] {
    let tmp = (mktemp --directory)
    let fake_converter = ($tmp | path join "ok_converter.nu")
    let outbox = ($tmp | path join "outbox")
    let sent_log = ($tmp | path join "sent.jsonl")

    'def main [input: string, output: string] { "ok" | save --force $output }' | save $fake_converter

    faxmodem convert-and-send $fake_converter "test/inputA.tiff" "--server=evil" --outbox $outbox --send-fn { |num, tiff|
        $"({num: $num, tiff: $tiff} | to json --raw)\n" | save --append $sent_log
    }

    assert equal ($sent_log | path exists) false
    rm --recursive --force $tmp
}

def test-blocklist [] {
    # Default blocklist blocks 10000 and 31205550144 (with or without leading '+')
    assert equal (faxmodem is-blocked "10000") true
    assert equal (faxmodem is-blocked "31205550144") true
    assert equal (faxmodem is-blocked "+31205550144") true
    assert equal (faxmodem is-blocked "82393") false

    # Extra numbers via FAXMODEM_BLOCKLIST env var
    let extra_blocked = (with-env { FAXMODEM_BLOCKLIST: "55555, +4912345" } {
        (faxmodem is-blocked "55555") and (faxmodem is-blocked "4912345") and (faxmodem is-blocked "10000")
    })
    assert equal $extra_blocked true

    # Blocked faxes in stream must not trigger handler
    let lines = [
        '{"ts":"2026-12-29T19:50:00.000Z","level":"info","component":"sip","msg":"inbound call 0 from <sip:10000@voip.eventphone.de>, answering (tag=in-10 -> /home/fax/inbox/b1.tif)"}'
        '{"ts":"2026-12-29T19:50:15.000Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-10 file=\"/home/fax/inbox/b1.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"10000\" sip_status=200 duration_ms=15000"}'
        '{"ts":"2026-12-29T19:51:00.000Z","level":"info","component":"sip","msg":"inbound call 1 from <sip:+31205550144@voip.eventphone.de>, answering (tag=in-11 -> /home/fax/inbox/b2.tif)"}'
        '{"ts":"2026-12-29T19:51:15.000Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-11 file=\"/home/fax/inbox/b2.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"31205550144\" sip_status=200 duration_ms=15000"}'
        '{"ts":"2026-12-29T19:52:00.000Z","level":"info","component":"sip","msg":"inbound call 2 from <sip:82393@voip.eventphone.de>, answering (tag=in-12 -> /home/fax/inbox/ok.tif)"}'
        '{"ts":"2026-12-29T19:52:15.000Z","level":"info","component":"receive","event":"fax received","msg":"tag=in-12 file=\"/home/fax/inbox/ok.tif\" result=\"OK\" pages=1 bit_rate=9600 v34=no ecm=yes remote_id=\"82393\" sip_status=200 duration_ms=15000"}'
    ]

    let out_file = (mktemp --suffix .jsonl)
    $lines | str join "\n" | faxmodem process-stream { |file, num|
        $"({file: $file, num: $num} | to json --raw)\n" | save --append $out_file
    } | ignore

    let received = (open $out_file | lines | each { |l| $l | from json })
    rm $out_file
    assert equal ($received | length) 1
    assert equal ($received | get 0 | get num) "82393"
}
