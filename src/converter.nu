use error.nu describe-error
use latex.nu [repair-latex sanitize-latex]
use tiff.nu fax-resolution

let MARKER = ">>>MARKER<<<"
let RESOLUTION_DPI = "204x196"
let PAGE_SIZE_PX = "1728x2292" # the standard fax width, A4 at 204 dpi is only 1687 wide
let PAGE_OFFSET_PT = 7.2 # centres A4 on the wider page
let OCR_DPI = 300 # what tesseract is trained on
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

\IfFileExists{tgpagella.sty}{\usepackage{tgpagella}}{}

\begin{document}

>>>MARKER<<<

\end{document}
'#

let ERROR_LINE_COUNT_MAX = 50
let ERROR_LINE_LENGTH_MAX = 80
let WRAPPER_ERROR = r#'\documentclass[11pt, a4paper]{article}
\usepackage[left=2.5cm, right=2.5cm, top=3cm, bottom=3cm]{geometry}
\usepackage{fvextra}

\begin{document}

\VerbatimInput[breaklines, breakanywhere, fontsize=\small]{error.txt}

\end{document}
'#

# The input comes from strangers. The environment is emptied because it holds the bot token, and tex
# cannot run commands or write outside of the work folder. TeX itself can still read every file of this
# user (openin_any=p does nothing since TeX Live 2026), so only sanitize-latex keeps snippets from it.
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
  let started = date now;
  try {
    ^env ...$environment ...$limits ...$command o+e> $log_path;
    print --stderr $"($command | first): ok in ((date now) - $started | format duration ms)";
  } catch {|err|
    let reason = if $err.exit_code? in $TIMEOUT_EXIT_CODES { $"timed out after ($STEP_TIMEOUT_S)s or was killed" } else { describe-error $err };
    let log = try { open --raw $log_path | decode utf-8 | lines | last ($ERROR_LINE_COUNT_MAX - 1) } catch { ["no log was written"] };
    error make --unspanned { msg: ([$"($command | first) failed: ($reason)" ...$log] | str join "\n") };
  }
}

# A note for the operator. The form feed lets the daemon log each note as its own message.
def note [message: string]: nothing -> nothing {
  print --stderr --no-newline $"($message)\n(char --integer 12)";
}

def assert-regular-file [path: string]: nothing -> nothing {
  if ($path | path type) != "file" {
    error make --unspanned { msg: $"expected a regular file: ($path)" };
  }
}

def tex-to-tiff [work_folder: string, log_path: string]: nothing -> string {
  let tiff_path = $work_folder ++ "/page.tiff";

  limited-run $work_folder $log_path [
    pdflatex --no-shell-escape --interaction=nonstopmode page.tex
  ];
  if ($work_folder ++ "/page.pdf" | path type) != "file" {
    error make --unspanned { msg: "the snippet has no content: LaTeX made no page" };
  }
  limited-run $work_folder ($log_path ++ ".gs") [
    gs -q -dSAFER -dBATCH -dNOPAUSE -sDEVICE=tiffg4 -sCompression=none $"-r($RESOLUTION_DPI)"
    -dFIXEDMEDIA $"-g($PAGE_SIZE_PX)" -sOutputFile=page.tiff
    -c $"<</PageOffset [($PAGE_OFFSET_PT) 0]>> setpagedevice" -f page.pdf
  ];
  assert-regular-file $tiff_path;

  return $tiff_path;
}

# ocr the fax -> repair and filter the latex -> compile it -> convert the pdf to a fax tiff
def fax-convert [folder: string, input: string, output: string]: nothing -> nothing {
  let ocr_folder = $folder ++ "/ocr";
  let snippet_folder = $folder ++ "/snippet";
  let error_folder = $folder ++ "/error";
  let txt_path = $ocr_folder ++ "/snippet.txt";
  let log_path = $folder ++ "/snippet.log";
  mkdir $ocr_folder $snippet_folder $error_folder;

  # `cp` only prints its write errors and still succeeds, `save` raises them
  open --raw $input | save --raw ($ocr_folder ++ "/input.tiff");
  # Low resolution faxes have pixels twice as high as wide, which ruins the OCR. Only tesseract reads
  # TIFF here, so it wraps the fax in a PDF that ghostscript renders again with square pixels.
  limited-run $ocr_folder ($folder ++ "/ocr-pdf.log") [tesseract input.tiff fax pdf];
  limited-run $ocr_folder ($folder ++ "/ocr-gs.log") [
    gs -q -dSAFER -dBATCH -dNOPAUSE -sDEVICE=pnggray -dDOINTERPOLATE
    (fax-resolution ($ocr_folder ++ "/fax.pdf") $OCR_DPI) -sOutputFile=page-%04d.png fax.pdf
  ];
  glob ($ocr_folder ++ "/page-*.png") | sort | str join "\n" | save ($ocr_folder ++ "/pages.txt");
  limited-run $ocr_folder ($folder ++ "/ocr.log") [tesseract pages.txt snippet --psm 6];
  assert-regular-file $txt_path;

  let ocr_text = open --raw $txt_path | decode utf-8;
  note $"OCR read:\n($ocr_text | str replace --all (char --integer 12) '' | str trim)";
  let snippet = $ocr_text | repair-latex | sanitize-latex;
  note $"LaTeX after repair:\n($snippet.text | str trim)";
  if ($snippet.removed | is-not-empty) {
    note $"commands that are not allowed: ($snippet.removed | str join ' ')";
  }
  $WRAPPER_SNIPPET | str replace --no-expand $MARKER $snippet.text | save ($snippet_folder ++ "/page.tex");

  let tiff_path = try {
    tex-to-tiff $snippet_folder $log_path
  } catch {|err|
    let snippet_error = describe-error $err;
    note $"snippet failed, replying with the error page: ($snippet_error)";
    $snippet_error
    | lines
    | each { str replace --all --regex '[^ -~]' ' ' | str substring --grapheme-clusters 0..<$ERROR_LINE_LENGTH_MAX }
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
  note "reply written";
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
    note $"cannot remove ($folder): (describe-error $err)";
  }
  if $failure != null {
    error make --unspanned { msg: $"fax conversion failed: ($failure)" };
  }
}
