let MARKER = ">>>MARKER<<<"
let RESOLUTION_DPI = "204x196"
let PAGE_WIDTH_PX = 1728 # the standard fax width, A4 at 204 dpi is only 1687
let STEP_TIMEOUT_S = 30
let FILE_SIZE_BYTES_MAX = 64_000_000
let MEMORY_SIZE_BYTES_MAX = 1_000_000_000
let TASK_COUNT_MAX = 128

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

def sandbox-run [work_folder: string, log_path: string, command: list<string>]: nothing -> nothing {
  let limits = [
    --user --scope --quiet --collect
    -p $"MemoryMax=($MEMORY_SIZE_BYTES_MAX)" -p MemorySwapMax=0 -p $"TasksMax=($TASK_COUNT_MAX)"
    timeout --kill-after=1 $"($STEP_TIMEOUT_S)"
    prlimit $"--fsize=($FILE_SIZE_BYTES_MAX)" --core=0
  ];
  let isolation = [
    --unshare-all --unshare-user --disable-userns --die-with-parent --new-session --cap-drop ALL
    --hostname sandbox --clearenv
    --setenv PATH /usr/bin --setenv HOME /tmp --setenv LANG C.UTF-8
    --ro-bind /usr /usr
    --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib /lib64
    --ro-bind /etc/fonts /etc/fonts
    --ro-bind /etc/ImageMagick-7 /etc/ImageMagick-7
    --ro-bind /etc/texmf /etc/texmf
    --ro-bind /var/lib/texmf /var/lib/texmf
    --dev /dev
    --size $"($FILE_SIZE_BYTES_MAX)" --tmpfs /tmp
    --bind $work_folder /tmp/work --chdir /tmp/work
  ];
  ^systemd-run ...$limits bwrap ...$isolation -- ...$command o+e> $log_path;
}

def assert-regular-file [path: string]: nothing -> nothing {
  if ($path | path type) != "file" {
    error make --unspanned { msg: $"expected a regular file: ($path)" };
  }
}

def tex-to-tiff [work_folder: string, log_path: string]: nothing -> string {
  let tiff_path = $work_folder ++ "/page.tiff";

  $FONT_CONFIG | save ($work_folder ++ "/luaotfload.conf");
  sandbox-run $work_folder $log_path [
    lualatex --no-shell-escape --no-socket --interaction=nonstopmode page.tex
  ];
  sandbox-run $work_folder ($log_path ++ ".magick") [
    magick -density $RESOLUTION_DPI -units PixelsPerInch page.pdf -background white -alpha remove
    -gravity center -extent $"($PAGE_WIDTH_PX)x" -threshold "50%"
    -type bilevel -depth 1 -strip page.tiff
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

  cp $input ($ocr_folder ++ "/input.tiff");
  sandbox-run $ocr_folder ($folder ++ "/ocr.log") [tesseract input.tiff snippet];
  assert-regular-file $txt_path;

  let snippet = open --raw $txt_path | decode utf-8;
  $WRAPPER_SNIPPET | str replace $MARKER $snippet | save ($snippet_folder ++ "/page.tex");

  let tiff_path = try {
    tex-to-tiff $snippet_folder $log_path
  } catch {
    open --raw $log_path
    | decode utf-8
    | lines
    | last $ERROR_LINE_COUNT_MAX
    | each { str replace --all --regex '[[:cntrl:]]' ' ' | str substring --grapheme-clusters 0..<$ERROR_LINE_LENGTH_MAX }
    | str join "\n"
    | save ($error_folder ++ "/error.txt");
    $WRAPPER_ERROR | save ($error_folder ++ "/page.tex");
    tex-to-tiff $error_folder ($folder ++ "/error.log")
  };

  cp $tiff_path $output;
}

def main [
  input: string
  output: string
]: nothing -> nothing {
  let folder = mktemp --directory;
  try {
    fax-convert $folder $input $output;
  } catch {|err|
    rm --recursive --force $folder;
    error make --unspanned { msg: $"fax conversion failed: ($err.msg)" };
  }
  rm --recursive --force $folder;
}
