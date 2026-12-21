#!/usr/bin/env perl
# zarr_long_bench.pl
#
# 長い記録(終夜の脳波くらい: 32ch × 10 時間 @500 Hz、int16 で 1.15 GB)を PDL::IO::Zarr で
# 書き・読みしたときの時間・大きさ・メモリを測る。データは make_zarr_testdata_eeg.pl の
# <prefix>.raw / <prefix>.json(正解)。1 回の実行で 1 つの段階だけを行い、最後に
# その段階のプロセスのピークのメモリを表示する(Linux は /proc の VmHWM。/proc の無い macOS では
# zarr_long_bench.sh が /usr/bin/time -l で測る)。
#
# 段階:
#   load    raw を読み込むだけ(ほかの段階のメモリの基準)
#   write   raw を読み込み、wzarr で <zarr> に書く。時間・ファイル数・大きさ
#   read    rzarr で全体を読み、raw とバイト列で照合する
#   window  30 秒窓を、始め・中ほど・終わり近くと、種を固定した乱数の位置で読む。窓ごとに
#           ファイルを開き直す(開いたまま読み直さない)。raw の同じ範囲(連続したバイト列)と照合する
#
# 使い方:
#   perl tools/zarr_long_bench.pl load   eeg_10h
#   perl tools/zarr_long_bench.pl write  eeg_10h eeg_10h.gzip.zarr --compressor gzip
#   perl tools/zarr_long_bench.pl write  eeg_10h eeg_10h.gzip_s.zarr --compressor gzip --shard-sec 600
#   perl tools/zarr_long_bench.pl read   eeg_10h eeg_10h.gzip.zarr
#   perl tools/zarr_long_bench.pl window eeg_10h eeg_10h.gzip.zarr --repeat 21
# 書き込みのチャンクは 10 秒 × 全チャンネル(--chunk-sec で変える)。

use strict;
use warnings;
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr wzarr);
use JSON::PP;
use Getopt::Long;
use File::Find;
use Time::HiRes qw(time);

my %o = (compressor => 'gzip', 'chunk-sec' => 10, 'shard-sec' => 0, repeat => 21, windows => 20, seed => 1);
GetOptions(\%o, 'compressor=s', 'level=i', 'chunk-sec=f', 'shard-sec=f', 'repeat=i', 'windows=i', 'seed=i')
    or usage();
my ($phase, $prefix, $zpath) = @ARGV;
usage() unless $phase && $prefix && ($phase eq 'load' || $zpath);
sub usage { die "usage: $0 load|write|read|window PREFIX [ZARR] [--compressor gzip|zstd|none] [--level N]"
              . " [--chunk-sec S] [--shard-sec S] [--repeat N] [--windows N] [--seed K]\n" }

my $meta = decode_json(do { local (@ARGV, $/) = "$prefix.json"; <> });
die "dtype $meta->{dtype}: only int16 is handled here\n" unless $meta->{dtype} eq 'int16';
my ($nch, $n) = @{ $meta->{pdl_dims} };
my $fs  = $meta->{fs};
my $raw = "$prefix.raw";
die "$raw: size does not match $prefix.json\n" unless -s $raw == $nch * $n * 2;
printf "PDL %s, PDL::IO::Zarr %s; data (%d, %d) short = %.2f GB, %.1f h @ %d Hz\n",
    $PDL::VERSION, $PDL::IO::Zarr::VERSION, $nch, $n, $nch * $n * 2 / 1e9, $n / $fs / 3600, $fs;

sub load_raw {
    my $t0 = time;
    my $x = zeroes(short, $nch, $n);
    open my $fh, '<:raw', $raw or die "$raw: $!";
    my $want = -s $raw;
    my $got  = sysread($fh, ${ $x->get_dataref }, $want);
    die "$raw: read $got of $want bytes\n" unless $got == $want;
    $x->upd_data;
    printf "load raw    %8.2f s\n", time - $t0;
    return $x;
}

# raw の時間 [s0, s0+len) を読む((nch, n) で dim0 が連続なので 1 つの連続したバイト列)
sub raw_window {
    my ($s0, $len) = @_;
    open my $fh, '<:raw', $raw or die "$raw: $!";
    sysseek($fh, $s0 * $nch * 2, 0) or die "$raw: seek: $!";
    my $buf = '';
    my $got = sysread($fh, $buf, $len * $nch * 2);
    die "$raw: short read\n" unless $got == $len * $nch * 2;
    return $buf;
}

sub tree_size {
    my ($dir) = @_;
    my ($files, $bytes) = (0, 0);
    find({ no_chdir => 1, wanted => sub { if (-f $_) { $files++; $bytes += -s _ } } }, $dir);
    return ($files, $bytes);
}

sub med { my @s = sort { $a <=> $b } @_; return $s[$#s / 2] }

if ($phase eq 'load') {
    load_raw();
}
elsif ($phase eq 'write') {
    my $x = load_raw();
    my $cs = int($o{'chunk-sec'} * $fs);
    my %w = (chunks => [$nch, $cs], compressor => $o{compressor}, overwrite => 1,
             dimension_names => ['channel', 'time'],
             attributes => { sampling_rate_hz => $fs, units => 'arbitrary', generator => $meta->{generator} });
    $w{level}  = $o{level} if defined $o{level};
    $w{shards} = [$nch, int($o{'shard-sec'} * $fs)] if $o{'shard-sec'};
    my $t0 = time;
    wzarr($x, $zpath, %w);
    my $dt = time - $t0;
    my ($files, $bytes) = tree_size($zpath);
    printf "write       %8.2f s  %s%s, chunk %g s%s\n", $dt, $o{compressor},
        defined $o{level} ? " level $o{level}" : '', $o{'chunk-sec'},
        $o{'shard-sec'} ? ", shard $o{'shard-sec'} s" : '';
    printf "size        %8.1f MB in %d files (%.1f%% of raw)\n", $bytes / 1e6, $files, 100 * $bytes / (-s $raw);
}
elsif ($phase eq 'read') {
    my $t0 = time;
    my $y = rzarr($zpath);
    my $dt = time - $t0;
    printf "read all    %8.2f s\n", $dt;
    peak('after rzarr, before loading raw to compare');
    die "dims (@{[ $y->dims ]}) differ from ($nch, $n)\n" unless join(',', $y->dims) eq "$nch,$n";
    die "type " . $y->type . " is not short\n" unless $y->type == short;
    my $x = load_raw();
    my $same = ${ $y->get_dataref } eq ${ $x->get_dataref };
    print "compare     ", ($same ? "all $nch x $n values equal to raw" : "DIFFERS from raw"), "\n";
    exit 1 unless $same;
}
elsif ($phase eq 'window') {
    my $w = int(30 * $fs);
    my $last = $n - $w;
    my @pos = (['start', 0], ['middle', int($n / 2) - int($w / 2)], ['end', $last]);
    srand($o{seed});
    push @pos, map { ['random', int(CORE::rand($last + 1))] } 1 .. $o{windows};
    my ($bad, @all) = (0);
    for my $p (@pos) {
        my ($name, $s0) = @$p;
        my $spec = sprintf ':,%d:%d', $s0, $s0 + $w - 1;
        my @t;
        my $y;
        for (1 .. ($name eq 'random' ? 1 : $o{repeat})) {
            my $t0 = time;
            my $z = PDL::IO::Zarr->open($zpath);
            $y = $z->read($spec);
            push @t, (time - $t0) * 1e3;
        }
        push @all, @t;
        my $ok = ${ $y->get_dataref } eq raw_window($s0, $w);
        $bad++ unless $ok;
        printf "window %-6s at %7.1f s  %7.2f ms%s  %s\n", $name, $s0 / $fs, med(@t),
            @t > 1 ? " (median of " . scalar(@t) . ")" : '', $ok ? 'ok' : 'DIFFERS'
            if $name ne 'random';
    }
    my @r = @all[-$o{windows} .. -1];
    printf "window random x%d (seed %d)  median %.2f ms, max %.2f ms  %s\n", $o{windows}, $o{seed},
        med(@r), (sort { $b <=> $a } @r)[0], $bad ? "$bad DIFFER" : 'all ok';
    exit 1 if $bad;
}
else { usage() }

peak();

# ここまでのピークのメモリ(Linux のみ。macOS の zarr_long_bench.sh は段階全体のピークを time -l で出す)
sub peak {
    my ($note) = @_;
    open my $st, '<', '/proc/self/status' or return;
    while (<$st>) {
        printf "peak memory %8.0f MB (VmHWM%s)\n", $1 / 1024, $note ? ", $note" : '' if /^VmHWM:\s+(\d+)\s+kB/;
    }
}
