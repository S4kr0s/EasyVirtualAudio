#!/bin/sh
# Verifies Localizable.strings (en & de) against App/UI and App/Core sources and optional .stringsdata.
set -eu
STRINGSDATA="${1:-}"; [ -z "$STRINGSDATA" ] || STRINGSDATA=$(cd "$STRINGSDATA" && pwd)
cd "$(dirname "$0")/.."
export STRINGSDATA ROOT="$PWD"
exec /usr/bin/perl -CSD -w - App/UI App/Core <<'PERL'
use strict; use JSON::PP; use File::Find;
my (@files, %used, @problems, %shown, %src, %rawen, %rawde);
find(sub { push @files, $File::Find::name if /\.swift$/ }, @ARGV);
my $interp = qr/\\\((?:[^()]++|(\((?:[^()]++|(?-1))*\)))*\)/;
my $lit = qr/"((?:[^"\\]|\\[^(]|$interp)*)"/;
my $ui = qr/(?:\bText|\bButton|\bToggle|\bPicker|\bLabeledContent|\bTextField|\bLabel|\bStepper|\bSection|\bContentUnavailableView|\.help|\.accessibilityLabel|\.confirmationDialog|\.navigationTitle|\bMenu|\bLink|\bProgressView|\bGroupBox|\bDisclosureGroup|\bSecureField|\bWindow|\bWindowGroup|\bMenuBarExtra|\.alert|\.navigationSubtitle|\.accessibilityHint|\.accessibilityValue|\.badge)\(\s*/;
my $arg = qr/[(,]\s*(?:value|title|subtitle|message|label|disclaimer|description|prompt|placeholder|caption|summary|detail|hint|tagline)\s*:\s*/;
sub norm { my $k = shift; $k =~ s/$interp/%/g; $k =~ s/\\"/"/g; $k =~ s/\\n/\n/g; $k }

for my $f (sort @files) {
    open my $fh, '<:encoding(UTF-8)', $f or die "$f: $!"; $src{$f} = [<$fh>];
    my ($n, $prev) = (0, '');
    for my $line (@{$src{$f}}) {
        $n++; my $above = $prev; $prev = $line; next if $line =~ m{^\s*//};
        if ($f =~ m{App/UI/}) {
            $shown{$1} = 1 if $line =~ m{//\s*l10n:\s*(?:\w+\.)*([a-z_]\w*)\b(?!\()};
            (my $c = $line) =~ s{\s//.*$}{};
            $shown{$1} = 1 while $c =~ /$ui(?:verbatim:\s*)?(?:\w+\.)*([A-Za-z_]\w*)\s*[,)]/g;
            $shown{$1} = 1 while $c =~ /$arg(?:\w+\.)*([A-Za-z_]\w*)\s*[,)]/g;
            if ($line !~ m{//\s*l10n:} && $above !~ m{^\s*//\s*l10n:}) {
                (my $code = ($above =~ /$ui$/ ? "Text(" : "") . $line) =~ s{\s//.*$}{};
                push @problems, "$f:$n: display text from a non-literal; mark where it is localized with // l10n: <source>"
                    if $code =~ /$ui(?:verbatim:\s*)?(?=[A-Za-z_(\$])(?!\w+:\s)(?!String\(localized:)/ || $code =~ /$ui(?:verbatim:\s*)?$lit\s*\+/ || $code =~ /$arg(?=[a-z_(])/;
            }
        }
        while ($line =~ /String\(localized:\s*$lit/g) { $used{norm($1)} //= "$f:$n"; }
        while ($line =~ /$ui$lit/g) { my $k = norm($1); $used{$k} //= "$f:$n" if $k =~ /\p{L}{2}/; }
        (my $bare = $line) =~ s/$interp//g; next if $bare =~ /systemName|systemImage:|symbol/;
        push @problems, "$f:$n: Text(verbatim:) with words; use a localized key" if $bare =~ /Text\(verbatim:\s*"[^"]*\p{L}{2}/;
        push @problems, "$f:$n: bare literal in a ternary; wrap each branch in String(localized:)" if $bare =~ /\?\s*"(?=[^"]*\p{L}{2})[^"]*[\p{Lu} ][^"]*"\s*:\s*"/ && $bare !~ /String\(localized:/;
        if ($f =~ m{App/UI/}) {
            push @problems, "$f:$n: display text returned as a bare literal; use String(localized:)" if $bare =~ /\breturn\s+"[^"]*\p{L}\s\p{L}/;
            push @problems, "$f:$n: display text stored as a bare literal; use String(localized:)" if $bare =~ /(?:\b(?:let|var)\s+\w+(?:\s*:\s*String\??)?\s*=|\?\?)\s*"(?:[^"]*\p{L}\s\p{L}|\p{Lu}\p{Ll}+[.!…]?")/;
        }
    }
}
for my $f (sort @files) {
    my $text = join '', map { (my $l = $_) =~ s{^\s*//.*}{}; $l =~ s{\s//.*}{}; $l } @{$src{$f}};
    while ($text =~ /\b(?:(?:let|var)\s+)?([A-Za-z_]\w*)(?:\s*:\s*String\??)?\s*(?:=|\{\s*(?:return\s+)?)\s*"([^"\n]*)"/g) {
        next unless $shown{$1} && $2 =~ /\p{L}{2}/;
        push @problems, sprintf("%s:%d: \"%s\" is shown through %s verbatim; use String(localized:)", $f, 1 + (() = substr($text, 0, $-[2]) =~ /\n/g), $2, $1);
    }
    while ($text =~ /\b(?:var\s+([A-Za-z_]\w*)\s*:|func\s+([A-Za-z_]\w*)\s*\([^)]*\)\s*->)\s*String\??\s*(\{((?:[^{}]++|(?3))*)\})/g) {
        my ($name, $body, $start) = ($1 // $2, $4, $-[4]); next unless $shown{$name};
        (my $plain = $body) =~ s/String\(\s*localized:\s*$lit|\bcomment:\s*$lit/' ' x length($&)/ge;
        while ($plain =~ /$lit/g) {
            (my $w = $1) =~ s/$interp//g; next unless $w =~ /\p{L}{2}/;
            push @problems, sprintf("%s:%d: \"%s\" is shown through %s verbatim; use String(localized:)", $f, 1 + (() = substr($text, 0, $start + $-[0]) =~ /\n/g), $1, $name);
        }
    }
}
sub table {
    my ($path, $raw) = @_; my %t; open my $fh, '<:encoding(UTF-8)', $path or die "$path: $!";
    local $/; my $s = <$fh>; $s =~ s{/\*.*?\*/}{}gs;
    while ($s =~ /"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;/g) {
        my ($k, $v) = ($1, $2); for ($k, $v) { s/\\"/"/g; s/\\n/\n/g; }
        (my $nk = $k) =~ s/%(?:\d+\$)?(?:lld|ld|d|lf|f|@)/%/g; $t{$nk} = $v; $raw->{$k} = 1;
    } \%t
}
my %tables = (en => table('App/Resources/en.lproj/Localizable.strings', \%rawen), de => table('App/Resources/de.lproj/Localizable.strings', \%rawde));
for my $k (sort keys %rawen) { push @problems, "de: no entry for the exact key \"$k\"" unless $rawde{$k}; }
for my $k (sort keys %rawde) { push @problems, "en: no entry for the exact key \"$k\"" unless $rawen{$k}; }
for my $lang (sort keys %tables) {
    for my $k (sort keys %used) { push @problems, "$used{$k}: no $lang entry for \"$k\"" unless exists $tables{$lang}{$k}; }
    for my $k (sort keys %{$tables{$lang}}) { push @problems, "$lang: unused key \"$k\"" unless exists $used{$k}; }
}
if ($ENV{STRINGSDATA}) {
    my $n = 0;
    for my $f (sort glob("$ENV{STRINGSDATA}/*.stringsdata")) {
        open my $fh, '<:raw', $f or die "$f: $!"; my $d = decode_json(do { local $/; <$fh> });
        next unless index($d->{source}, "$ENV{ROOT}/App/") == 0 && -e $d->{source};
        (my $src = $d->{source}) =~ s/^\Q$ENV{ROOT}\E\///;
        for my $e (@{ $d->{tables}{Localizable} || [] }) {
            my $k = $e->{key}; $n++; (my $w = $k) =~ s/%(?:\d+\$)?(?:lld|ld|d|lf|f|@)//g; next unless $w =~ /\p{L}{2}/;
            for my $lang (['en', \%rawen], ['de', \%rawde]) { push @problems, "$src:$e->{location}{startingLine}: no $lang->[0] entry for the compiled key \"$k\"" unless $lang->[1]{$k}; }
        }
    }
    push @problems, "no compiler keys for App/ in $ENV{STRINGSDATA}" unless $n;
}
if (@problems) { print "$_\n" for @problems; printf "check-strings: %d problem(s)\n", scalar @problems; exit 1; }
printf "check-strings: %d keys, en and de complete\n", scalar keys %used;
PERL
