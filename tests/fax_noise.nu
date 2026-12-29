#!/usr/bin/env nu

# Fax line noise simulator for testing OCR & LaTeX repair accuracy decay.
#
# Simulates realistic physical/G.711 fax degradations on a bilevel TIFF:
#   - Impulse (salt-and-pepper) line speckle
#   - Horizontal scanline dropouts / streaks (lost RTP packets in non-ECM mode)
#   - Thermal ink bleed / slight defocus before bilevel thresholding
#   - Paper-feed skew (small rotation angle)
#   - Upside-down page feed (180-degree rotation)
#   - Standard-resolution (204x98 DPI) vertical downsampling

# Deterministic pseudo-random integer in [0, max_val) using an LCG.
def lcg-next [seed: int]: nothing -> int {
    (($seed * 1103515245) + 12345) mod 2147483648
}

# Build ImageMagick `-draw` directives for horizontal scanline dropouts/streaks.
def build-streak-draws [
    width: int
    height: int
    count: int
    seed: int
]: nothing -> list<string> {
    if $count <= 0 {
        return []
    }

    mut s = $seed
    mut args = []
    for _ in 0..<$count {
        $s = (lcg-next $s)
        let y = ($s mod $height)
        $s = (lcg-next $s)
        let h = (1 + ($s mod 3))
        $s = (lcg-next $s)
        let is_black = (($s mod 4) == 0)
        $s = (lcg-next $s)
        let x0 = ($s mod ($width // 4))
        $s = (lcg-next $s)
        let span = (($width // 3) + ($s mod (($width * 2) // 3)))
        let x1 = ([$width ($x0 + $span)] | math min)
        let color = if $is_black { "black" } else { "white" }
        $args = ($args | append ["-fill", $color, "-draw", $"rectangle ($x0),($y) ($x1),($y + $h)"])
    }
    $args
}

# Detect ImageMagick 7 (`magick`) vs ImageMagick 6 (`convert`/`identify`).
def imagemagick-cmds []: nothing -> record<identify: list<string>, convert: list<string>> {
    if (which magick | is-not-empty) {
        { identify: [magick identify], convert: [magick] }
    } else if (which convert | is-not-empty) and (which identify | is-not-empty) {
        { identify: [identify], convert: [convert] }
    } else {
        error make --unspanned { msg: "ImageMagick not found: install `imagemagick` (provides `magick` or `convert`/`identify`)" }
    }
}

# Apply simulated fax line noise to `input` and write a bilevel TIFF to `output`.
export def simulate-fax-noise [
    input: path
    output: path
    --level: float = 0.0     # Noise severity from 0.0 (clean) to 1.0 (extreme)
    --skew: float = 0.0      # Paper-feed skew angle in degrees (overrides auto-skew if non-zero)
    --upside-down            # Rotate page 180 degrees (upside-down fax feed)
    --low-res                # Downsample to standard fax 204x98 DPI (half vertical resolution)
    --seed: int = 42         # Deterministic PRNG seed for noise and scanline dropouts
]: nothing -> nothing {
    let clamped = if $level < 0.0 { 0.0 } else if $level > 1.0 { 1.0 } else { $level }
    let im = (imagemagick-cmds)

    let id_bin = ($im.identify | first)
    let id_args = (($im.identify | skip 1) | append ["-format", "%w %h", $"($input)[0]"])
    let id_res = (^$id_bin ...$id_args | complete)
    if $id_res.exit_code != 0 {
        error make --unspanned { msg: $"($id_bin) failed [exit=($id_res.exit_code)]: ($id_res.stderr | str trim)" }
    }
    let dims = ($id_res.stdout | str trim | split row " ")
    let width = ($dims.0 | into int)
    let height = ($dims.1 | into int)

    let effective_skew = if $skew != 0.0 {
        $skew
    } else if $clamped > 0.0 {
        # Subtle deterministic skew scaling up to +/- 2.5 deg at level=1.0
        let sign = if (($seed mod 2) == 0) { 1.0 } else { -1.0 }
        $sign * ($clamped * 2.5)
    } else {
        0.0
    }

    # Noise parameters scaled smoothly by level (0..1):
    # quadratic impulse keeps light noise realistic while heavy noise severely degrades OCR.
    let impulse_attenuate = ($clamped * $clamped * 0.08)
    let blur_sigma = ($clamped * 1.4)
    let streak_count = (($clamped * $clamped * 90.0) | math round | into int)
    let streak_args = (build-streak-draws $width $height $streak_count $seed)

    mut args = [$input, "-colorspace", "Gray", "-seed", ($seed | into string)]

    if $upside_down {
        $args = ($args | append ["-rotate", "180"])
    }

    if $effective_skew != 0.0 {
        $args = ($args | append ["-background", "white", "-rotate", ($effective_skew | math round --precision 2 | into string), "+repage"])
    }

    if $clamped > 0.0 {
        $args = ($args | append ["-blur", $"0x($blur_sigma | math round --precision 2)"])
        $args = ($args | append ["-attenuate", ($impulse_attenuate | math round --precision 3 | into string), "+noise", "Impulse"])
    }

    if ($streak_args | is-not-empty) {
        $args = ($args | append $streak_args)
    }

    if $low_res {
        let half_h = ($height // 2)
        $args = ($args | append ["-resize", $"($width)x($half_h)!", "-units", "PixelsPerInch", "-density", "204x98"])
    } else {
        $args = ($args | append ["-units", "PixelsPerInch", "-density", "204x196"])
    }

    $args = ($args | append ["+repage", "-threshold", "50%", "-type", "Bilevel", "-depth", "1", "-compress", "None", $output])

    let conv_bin = ($im.convert | first)
    let conv_args = (($im.convert | skip 1) | append $args)
    let res = (^$conv_bin ...$conv_args | complete)
    if $res.exit_code != 0 {
        error make --unspanned { msg: $"($conv_bin) failed [exit=($res.exit_code)]: ($res.stderr | str trim)" }
    }
}

# CLI entrypoint for generating noisy fax TIFFs.
def main [
    input: path              # Input TIFF/image file
    output: path             # Output bilevel TIFF file
    --level: float = 0.25    # Noise severity from 0.0 (clean) to 1.0 (extreme)
    --skew: float = 0.0      # Explicit paper-feed skew angle in degrees
    --upside-down            # Rotate page 180 degrees
    --low-res                # Downsample to standard fax 204x98 DPI
    --seed: int = 42         # Deterministic seed
] {
    simulate-fax-noise $input $output --level $level --skew $skew --upside-down=$upside_down --low-res=$low_res --seed $seed
    print $"wrote noisy fax TIFF: ($output) [level=($level), upside_down=($upside_down), low_res=($low_res), seed=($seed)]"
}
