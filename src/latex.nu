# Repairs OCR mistakes in a LaTeX snippet and removes everything that could read files.
#
# The commands and environments below are an allowlist and the vocabulary of the repair at once.
# Never add one that opens files, builds command names (\csname) or changes catcodes: a snippet comes
# from a stranger and its result is faxed back.

const MATH_ENVIRONMENTS = [
  equation align gather multline alignat flalign eqnarray math displaymath aligned gathered alignedat split
  cases matrix pmatrix bmatrix vmatrix Bmatrix Vmatrix smallmatrix array subequations
]
const TEXT_ENVIRONMENTS = [
  itemize enumerate description center flushleft flushright quote quotation verse verbatim abstract
  tabular table figure minipage proof theorem lemma corollary proposition definition remark example
]
const STARRED_ENVIRONMENTS = [equation align gather multline alignat flalign eqnarray table figure tabular]

const COMMANDS = "
  begin end item label ref eqref pageref tag notag nonumber caption footnote section subsection subsubsection
  paragraph title author date maketitle today newcommand renewcommand providecommand def let newtheorem
  text textbf textit textrm textsf texttt textsc textsl textup textmd textnormal emph underline enquote
  bfseries itshape ttfamily sffamily rmfamily scshape mdseries upshape normalfont bf it tt rm sf sc em
  tiny scriptsize footnotesize small normalsize large Large LARGE huge Huge centering raggedright raggedleft
  par noindent indent newline linebreak pagebreak newpage clearpage hspace vspace hfill vfill hrule vrule
  smallskip medskip bigskip quad qquad enspace thinspace phantom hphantom vphantom smash strut
  hline cline toprule midrule bottomrule cmidrule multicolumn arraystretch linewidth textwidth columnwidth
  hbox vbox mbox fbox makebox framebox parbox boxed rule raisebox llap rlap mathllap mathrlap mathclap
  LaTeX TeX ldots cdots vdots ddots dots dotsc dotsb textbackslash textasciitilde textasciicircum
  textbar textless textgreater textquoteright textquoteleft dag ddag S P copyright pounds ss ae AE oe OE aa AA o O l L i j
  mathbb mathcal mathfrak mathrm mathbf mathit mathsf mathtt mathscr boldsymbol bm mathnormal operatorname
  displaystyle textstyle scriptstyle scriptscriptstyle limits nolimits
  frac dfrac tfrac cfrac binom dbinom tbinom sqrt root over choose atop genfrac faktor substack stackrel
  overset underset overline overbrace underbrace overrightarrow overleftarrow widehat widetilde
  hat bar tilde vec dot ddot dddot acute grave check breve mathring not centernot prime
  left right middle big Big bigg Bigg bigl bigr Bigl Bigr biggl biggr Biggl Biggr bigm Bigm
  langle rangle lfloor rfloor lceil rceil lvert rvert lVert rVert vert Vert lbrace rbrace lbrack rbrack
  sum prod coprod int iint iiint oint idotsint bigcup bigcap bigvee bigwedge bigoplus bigotimes bigodot biguplus bigsqcup
  lim limsup liminf sup inf max min arg det dim ker deg gcd hom exp ln log lg Pr
  sin cos tan cot sec csc arcsin arccos arctan sinh cosh tanh coth
  alpha beta gamma delta epsilon varepsilon zeta eta theta vartheta iota kappa varkappa lambda mu nu xi
  pi varpi rho varrho sigma varsigma tau upsilon phi varphi chi psi omega
  Gamma Delta Theta Lambda Xi Pi Sigma Upsilon Phi Psi Omega
  infty partial nabla forall exists nexists emptyset varnothing hbar ell Re Im wp aleph beth imath jmath
  angle triangle square blacksquare Box Diamond qedhere qed top bot perp parallel mid nmid nparallel surd neg lnot flat natural sharp
  cdot times div pm mp ast star circ bullet cap cup sqcap sqcup uplus wedge vee land lor setminus wr amalg
  oplus ominus otimes oslash odot dagger ddagger bigcirc diamond ltimes rtimes
  leq geq le ge neq ne ll gg lll ggg leqslant geqslant lesssim gtrsim equiv sim simeq approx cong propto asymp doteq coloneqq eqqcolon
  prec succ preceq succeq subset supset subseteq supseteq subsetneq supsetneq nsubseteq sqsubseteq sqsupseteq in ni notin
  vdash dashv models vDash Vdash
  to gets mapsto longmapsto leftarrow rightarrow leftrightarrow Leftarrow Rightarrow Leftrightarrow
  longleftarrow longrightarrow longleftrightarrow Longleftarrow Longrightarrow Longleftrightarrow
  uparrow downarrow updownarrow Uparrow Downarrow Updownarrow nearrow searrow swarrow nwarrow
  hookrightarrow hookleftarrow twoheadrightarrow rightharpoonup rightharpoondown leftharpoonup leftharpoondown rightleftharpoons
  xrightarrow xleftarrow iff implies impliedby leadsto rightsquigarrow therefore because
  mod bmod pmod pod colon intertext shortintertext num unit qty SI si
"

# Stripped together with their arguments, so that the rest of the fax still compiles.
const STRIPPED = "input|include|includeonly|includegraphics|includepdf|subfile|import|usepackage|RequirePackage|documentclass|LoadClass|verbatiminput|VerbatimInput|BVerbatimInput|LVerbatimInput|lstinputlisting|InputIfFileExists|IfFileExists|bibliography|bibliographystyle|openin|openout|closein|closeout|read|readline|write|immediate|special|csname|endcsname|catcode|scantokens|everyeof|directlua|latelua|pdfximage|pdfobj|pdffiledump|pdffilesize|pdfmdfivesum|pdfprimitive|primitive|ExplSyntaxOn|makeatletter|makeatother"

# A snippet command that is not allowed gets this prefix. Own macros keep working under the new name,
# and everything else becomes an undefined command, whatever it did before.
const RENAME_PREFIX = "fax"

def environments []: any -> list<string> {
  $MATH_ENVIRONMENTS ++ $TEXT_ENVIRONMENTS ++ ($STARRED_ENVIRONMENTS | each { $in ++ "*" })
}

def commands []: any -> list<string> {
  $COMMANDS | split row --regex '\s+' | where { is-not-empty }
}

# The closest word, or null if nothing is close or two words are equally close.
def closest [word: string, words: list<string>, distance_max: int]: nothing -> any {
  let ranked = $words
    | where { (($in | str length) - ($word | str length) | math abs) <= $distance_max }
    | each {|candidate| { word: $candidate, distance: ($candidate | str distance $word) } }
    | where distance <= $distance_max
    | sort-by distance;
  if ($ranked | is-empty) { return null }
  if ($ranked | length) > 1 and $ranked.0.distance == $ranked.1.distance { return null }
  return $ranked.0.word;
}

# `^` is the character that tesseract misses most: it reads a quote, a star or a tilde instead.
def repair-math []: string -> string {
  $in
  | str replace --all --regex '[—–]' '-'
  | str replace --all --regex `([A-Za-z0-9}\)])\s?["“”‘’'®°»«*~]{1,2}\s?\{` '${1}^{'
  | str replace --all --regex `([A-Za-z0-9}\)])["“”‘’®°»«*~]{1,2}(\d)` '${1}^${2}'
  | str replace --all --regex '(_\{[^{}]*\})\s?\{' '${1}^{'
  | str replace --all --regex '(\\math[a-z]+\{\w+\})\s?\{' '${1}^{'
  | str replace --all --regex '\{([^{}()]*)\)\}' '{${1}}'
}

def repair-text-line []: string -> string {
  let line = $in;
  let dollar_count = $line | str replace --all '\$' '' | split chars | where $it == '$' | length;
  # an odd number of dollars: the closing one at the end of the line was read as a similar character
  let closed = if $dollar_count mod 2 == 0 {
    $line
  } else if $line =~ '(^|\s)S(?=[A-Za-z]? ?\\[a-z])' {
    $line | str replace --regex '(^|\s)S(?=[A-Za-z]? ?\\[a-z])' '${1}$$'
  } else {
    $line | str replace --regex '[S5%8]([.,;:]?)\s*$' '$$${1}'
  };
  let closed = $closed | str replace --all --regex '\{([^{}()]*)\)\}' '{${1}}';
  if ($closed | str contains '\$') { return $closed }
  return ($closed | split row '$' | enumerate | each {|part|
    if $part.index mod 2 == 1 { $part.item | repair-math } else { $part.item }
  } | str join '$');
}

# Fix a single environment name candidate against known environments.
def match-environment [
  raw_name: string
  kind: string
  open: any
  known: list<string>
]: nothing -> any {
  let raw = $raw_name | str replace --all ' ' '';
  let name = $raw | str replace --regex '(?<=[a-z])[^A-Za-z]+$|(?<=[a-z]{3})x\*?$' '*';
  let distance_max = [1 (($name | str length) // 3)] | math max;
  if $kind == "end" and $open != null and (($open | str distance $name) <= $distance_max) {
    $open
  } else if $raw in $known {
    $raw
  } else if $name in $known {
    $name
  } else {
    closest $name $known $distance_max
  }
}

# Fix standalone \begin / \end lines where `{` or `}` was misread as a letter or has trailing noise
# (e.g. `\beginiequat tony`, `\beginiequation}+`).
def repair-garbled-env-lines []: string -> string {
  let known = environments;
  $in
  | lines
  | each {|line|
    let m = $line | parse --regex '^(?<indent>\s*)(?:\\[A-Za-z]?|[A-Za-z|/])?(?<kind>begin|end)\s*(?<open>[{(\[il1|c])?\s*(?<name>[A-Za-z0-9 *]{2,20})\s*(?<close>[})\]])?(?<trail>[^A-Za-z0-9\\{}()\[\]\s]{0,3})\s*$';
    if ($m | is-empty) { return $line }
    let row = $m | first;
    # Already has real braces and no trailing speckle -> let repair-environments handle it with open-stack tracking
    if ($row.open in ['{' '(' '[']) and ($row.close in ['}' ')' ']']) and ($row.trail | is-empty) { return $line }
    # Try matching name as-is, and also with a trailing misread `}` (`y`, `j`, `1`, `|`, `t`) stripped
    let candidates = [
      $row.name
      ($row.name | str replace --regex '[yj1|t]\s*$' '')
    ] | uniq | where { ($in | str trim | str length) >= 2 };
    let matched = $candidates | each {|c| match-environment $c $row.kind null $known } | compact;
    if ($matched | is-empty) { return $line }
    $"($row.indent)\\($row.kind){($matched | first)}"
  }
  | str join "\n"
}

# Fix the name in every \begin and \end, preferring the name of the environment that is open.
def repair-environments []: string -> string {
  let known = environments;
  let pieces = $in
    | repair-garbled-env-lines
    | parse --regex `(?s)(?<before>.*?)(?<tag>(?<![A-Za-z\\])(?:\\[A-Za-z]?|[A-Za-z|/])?(?<kind>begin|end) ?[{(\[](?<name>[^{}()\[\]\\\n]{2,20})[})\]]|\z)`;
  let result = $pieces | reduce --fold { text: "", open: [] } {|piece, state|
    if ($piece.kind | is-empty) { return { text: ($state.text ++ $piece.before ++ $piece.tag), open: $state.open } }
    let open = $state.open | last 1 | get -o 0;
    let fixed = match-environment $piece.name $piece.kind $open $known;
    if $fixed == null { return { text: ($state.text ++ $piece.before ++ $piece.tag), open: $state.open } }
    let still_open = if $piece.kind == "begin" { $state.open ++ [$fixed] } else { $state.open | drop 1 };
    { text: $"($state.text)($piece.before)\\($piece.kind){($fixed)}", open: $still_open }
  };
  return $result.text;
}

# Math lines get the math repairs and lose blank lines, which are an error in display math.
def repair-lines []: string -> string {
  let math_begin = '\\begin\{(' ++ ($MATH_ENVIRONMENTS | str join '|') ++ ')\*?\}|(?<!\\)\\\[';
  let math_end = '\\end\{(' ++ ($MATH_ENVIRONMENTS | str join '|') ++ ')\*?\}|(?<!\\)\\\]';
  let result = $in | lines | reduce --fold { lines: [], depth: 0 } {|raw, state|
    let line = if $state.depth > 0 { $raw | str replace --regex '\\[1lI|]\]\s*$' '\]' } else { $raw };
    let begins = $line | parse --regex $"\(?<tag>($math_begin))" | length;
    let ends = $line | parse --regex $"\(?<tag>($math_end))" | length;
    let depth = [0 ($state.depth + $begins - $ends)] | math max;
    if ($line | str trim | is-empty) and $state.depth > 0 { return $state }
    let fixed = if $state.depth > 0 or $begins > 0 { $line | repair-math } else { $line | repair-text-line };
    { lines: ($state.lines ++ [$fixed]), depth: $depth }
  };
  return ($result.lines | str join "\n");
}

# Misread characters that never occur in LaTeX source, or never at that place.
def repair-characters []: string -> string {
  $in
  | str replace --all '§' '$'
  | str replace --all '¢' 'c'
  | str replace --all --regex '[‘’]' "'"
  | str replace --all --regex '[“”]' '"'
  | str replace --all --regex '(?m)^(\s*)[N|]\[' '${1}\['
  | str replace --all --regex '(?<!\\)\\([A-Za-z]?)1([A-Za-z]{2,})' '\${1}${2}'
  | lines
  | each {
    str replace --regex '^(\s*\\(?:begin|end)\{[^{}]*\})[})]\s*$' '${1}'
    | str replace --regex '^(\s*\\begin\{(?:tabular|array)\}\{)1' '${1}l'
    | if ($in | parse --regex '(?<brace>\{)' | length) > ($in | parse --regex '(?<brace>\})' | length) {
      $in | str replace --regex '\{([^{}()]*)\)' '{${1}}'
    } else { $in }
  }
  | str join "\n"
}

def split-tokens []: string -> list<string> {
  $in | parse --regex '(?s)(?<token>\\[A-Za-z]+|\\.|[^\\]+|\\)' | get token
}

def repair-commands []: string -> string {
  let text = $in;
  let known = commands;
  let defined = $text | parse --regex '\\(?:newcommand|renewcommand|providecommand|def|let)\*?\s*\{?\s*\\(?<name>[A-Za-z]+)' | get name;
  return ($text | split-tokens | each {|token|
    let name = $token | str substring 1..;
    let is_unknown = ($token =~ '^\\[A-Za-z]{3,}$') and $name not-in $known and $name not-in $defined;
    if not $is_unknown { return $token }
    let distance_max = if ($name | str length) >= 7 { 2 } else { 1 };
    let fixed = closest $name $known $distance_max;
    if $fixed == null { $token } else { $"\\($fixed)" }
  } | str join);
}

# Guess the LaTeX that was on the paper from the text that tesseract read.
export def repair-latex []: string -> string {
  $in
  | str replace --all (char --integer 12) "\n"
  | repair-characters
  | repair-environments
  | repair-commands
  | repair-lines
}

# Remove everything that is not known to be harmless. Runs last: nothing may change its result.
export def sanitize-latex []: string -> record<text: string, removed: list<string>> {
  # ^^5c is another way to write a backslash
  let source = $in | str replace --all --regex '\^(?=\s*\^)' '^ ';
  let stripped_pattern = '\\(?:' ++ $STRIPPED ++ ')(?![A-Za-z])\*?(?:\s*\[[^\]]*\])?(?:\s*\{[^{}]*\})*';
  let document_pattern = '\\(?:begin|end)\s*\{document\}';
  let stripped = $source | parse --regex $"\(?<command>($stripped_pattern))" | get command;
  let text = $source
    | str replace --all --regex $stripped_pattern ' '
    | str replace --all --regex $document_pattern ' ';

  let known = commands;
  let environment_pattern = '^\s*\{(' ++ (environments | each { str replace '*' '\*' } | str join '|') ++ ')\}';
  let tokens = $text | split-tokens;
  let checked = $tokens | enumerate | each {|token|
    let name = $token.item | str substring 1..;
    let is_command = $token.item =~ '^\\[A-Za-z]+$';
    let is_allowed = if $name in [begin end] {
      ($tokens | get -o ($token.index + 1) | default "") =~ $environment_pattern
    } else {
      $name in $known
    };
    if $is_command and not $is_allowed { { text: $"\\($RENAME_PREFIX)($name)", removed: $token.item } } else { { text: $token.item, removed: null } }
  };
  return {
    text: ($checked | get text | str join)
    removed: ($stripped ++ ($checked | get removed | compact) | uniq)
  };
}
