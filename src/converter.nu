use error.nu describe-error

let MARKER = ">>>MARKER<<<"
let RESOLUTION_DPI = "204x196"
let PAGE_SIZE_PX = "1728x2292" # the standard fax width, A4 at 204 dpi is only 1687 wide
let PAGE_OFFSET_PT = 7.2 # centres A4 on the wider page
let STEP_TIMEOUT_S = 30
let TIMEOUT_EXIT_CODES = [124 137]
let FILE_SIZE_BYTES_MAX = 64_000_000
let MEMORY_SIZE_BYTES_MAX = 1_000_000_000

let WRAPPER_SNIPPET = r#'\documentclass[11pt, a4paper]{article}
\usepackage[T1]{fontenc}
\usepackage[english]{babel}
\usepackage[left=2.5cm, right=2.5cm, top=3cm, bottom=3cm]{geometry}
\usepackage[tracking=true]{microtype}
\usepackage{aliascnt}
\usepackage{amsmath}
\usepackage{amssymb}
\usepackage{amsthm}
\usepackage{array}
\usepackage{booktabs}
\usepackage{caption}
\usepackage{centernot}
\usepackage{enumerate}
\usepackage{epigraph}
\usepackage{etoolbox}
\usepackage{faktor}
\usepackage{float}
\usepackage{fontspec}
\usepackage{fvextra}
\usepackage{lmodern}
\usepackage{mathtools}
\usepackage{ragged2e}
\usepackage{siunitx}
\usepackage{verbatim}
\usepackage{wrapfig}
\usepackage{xcolor}
\usepackage{xparse}
\usepackage{xurl}
\usepackage{csquotes}

\setmainfont{texgyrepagella}[
  Extension=.otf,
  UprightFont=*-regular,
  BoldFont=*-bold,
  ItalicFont=*-italic,
  BoldItalicFont=*-bolditalic,
]

\begin{document}

>>>MARKER<<<

\end{document}
'#

let ERROR_LINE_COUNT_MAX = 50
let ERROR_LINE_LENGTH_MAX = 80
let WRAPPER_ERROR = r#'\documentclass[11pt, a4paper]{article}
\usepackage[left=2.5cm, right=2.5cm, top=3cm, bottom=3cm]{geometry}
\usepackage{fontspec}
\usepackage{fvextra}

\begin{document}

\VerbatimInput[breaklines, breakanywhere, fontsize=\small]{error.txt}

\end{document}
'#

let FONT_CONFIG = "[db]\nlocation-precedence = local\n"

# The input comes from strangers. The environment is emptied because it holds the bot token, and tex
# cannot run commands or write outside of the work folder. It can still READ every file that this user
# can read: luatex ignores openin_any.
def limited-run [work_folder: string, log_path: string, command: list<string>]: nothing -> nothing {
  let environment = [
    --ignore-environment $"--chdir=($work_folder)"
    $"PATH=($env.PATH | str join ':')" $"HOME=($work_folder)" $"TMPDIR=($work_folder)" LANG=C.UTF-8
    openout_any=p
  ];
  let limits = [
    timeout --kill-after=1 $"($STEP_TIMEOUT_S)"
    prlimit $"--as=($MEMORY_SIZE_BYTES_MAX)" $"--fsize=($FILE_SIZE_BYTES_MAX)" --core=0
  ];
  try {
    ^env ...$environment ...$limits ...$command o+e> $log_path;
  } catch {|err|
    let reason = if $err.exit_code? in $TIMEOUT_EXIT_CODES { $"timed out after ($STEP_TIMEOUT_S)s or was killed" } else { describe-error $err };
    let log = try { open --raw $log_path | decode utf-8 | lines | last ($ERROR_LINE_COUNT_MAX - 1) } catch { ["no log was written"] };
    error make --unspanned { msg: ([$"($command | first) failed: ($reason)" ...$log] | str join "\n") };
  }
}

def assert-regular-file [path: string]: nothing -> nothing {
  if ($path | path type) != "file" {
    error make --unspanned { msg: $"expected a regular file: ($path)" };
  }
}

def tex-to-tiff [work_folder: string, log_path: string]: nothing -> string {
  let tiff_path = $work_folder ++ "/page.tiff";

  $FONT_CONFIG | save ($work_folder ++ "/luaotfload.conf");
  limited-run $work_folder $log_path [
    lualatex --no-shell-escape --no-socket --interaction=nonstopmode page.tex
  ];
  assert-regular-file ($work_folder ++ "/page.pdf");
  limited-run $work_folder ($log_path ++ ".gs") [
    gs -q -dSAFER -dBATCH -dNOPAUSE -sDEVICE=tiffg4 -sCompression=none $"-r($RESOLUTION_DPI)"
    -dFIXEDMEDIA $"-g($PAGE_SIZE_PX)" -sOutputFile=page.tiff
    -c $"<</PageOffset [($PAGE_OFFSET_PT) 0]>> setpagedevice" -f page.pdf
  ];
  assert-regular-file $tiff_path;

  return $tiff_path;
}

# copy tif -> ocr tif -> compile tex -> convert pdf to tif
def fax-convert [folder: string, input: string, output: string]: nothing -> nothing {
  let ocr_folder = $folder ++ "/ocr";
  let snippet_folder = $folder ++ "/snippet";
  let error_folder = $folder ++ "/error";
  let txt_path = $ocr_folder ++ "/snippet.txt";
  let log_path = $folder ++ "/snippet.log";
  mkdir $ocr_folder $snippet_folder $error_folder;

  # `cp` only prints its write errors and still succeeds, `save` raises them
  open --raw $input | save --raw ($ocr_folder ++ "/input.tiff");
  limited-run $ocr_folder ($folder ++ "/ocr.log") [tesseract input.tiff snippet];
  assert-regular-file $txt_path;

  let snippet = open --raw $txt_path | decode utf-8;
  $WRAPPER_SNIPPET | str replace $MARKER $snippet | save ($snippet_folder ++ "/page.tex");

  let tiff_path = try {
    tex-to-tiff $snippet_folder $log_path
  } catch {|err|
    let snippet_error = describe-error $err;
    print --stderr $"snippet failed, replying with the error page: ($snippet_error)";
    $snippet_error
    | lines
    | each { str replace --all --regex '[[:cntrl:]]' ' ' | str substring --grapheme-clusters 0..<$ERROR_LINE_LENGTH_MAX }
    | str join "\n"
    | save ($error_folder ++ "/error.txt");
    $WRAPPER_ERROR | save ($error_folder ++ "/page.tex");
    try {
      tex-to-tiff $error_folder ($folder ++ "/error.log")
    } catch {|page_err|
      error make --unspanned { msg: $"the error page failed: (describe-error $page_err)\nit was for: ($snippet_error)" };
    }
  };

  open --raw $tiff_path | save --raw --force $output;
}

def main [
  input: string
  output: string
]: nothing -> nothing {
  let folder = try { mktemp --directory } catch {|err|
    error make --unspanned { msg: $"cannot create a work folder: (describe-error $err)" };
  };
  let failure = try {
    fax-convert $folder $input $output;
    null
  } catch {|err| describe-error $err };
  try { rm --recursive --force $folder } catch {|err|
    print --stderr $"cannot remove ($folder): (describe-error $err)";
  }
  if $failure != null {
    error make --unspanned { msg: $"fax conversion failed: ($failure)" };
  }
}
