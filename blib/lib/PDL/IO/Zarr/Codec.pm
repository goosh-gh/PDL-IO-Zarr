package PDL::IO::Zarr::Codec;

# Zarr v3 のコーデックの振り分けと、バイト列 → バイト列のコーデック(gzip・zstd・crc32c)。
# PDL に依存しない(ファイルの層)。配列 → 配列(transpose)と配列 → バイト列(bytes)は
# PDL::IO::Zarr の側で PDL を使って処理する。

use strict;
use warnings;
use Carp qw(croak);
use IO::Compress::Gzip qw(gzip $GzipError);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);

our $VERSION = '0.01';

my %AA = map { $_ => 1 } qw(transpose);
my %AB = map { $_ => 1 } qw(bytes);
my %BB = map { $_ => 1 } qw(gzip zstd crc32c);

my $HAVE_ZSTD;
sub have_zstd {
    $HAVE_ZSTD //= eval { require Compress::Stream::Zstd; 1 } ? 1 : 0;
}

my $HAVE_CRC;
sub _crc32c {
    $HAVE_CRC //= eval { require Digest::CRC; 1 } ? 1 : 0;
    croak "the crc32c codec needs Digest::CRC" unless $HAVE_CRC;
    my $d = Digest::CRC->new(width => 32, init => 0xffffffff, xorout => 0xffffffff,
                             refin => 1, refout => 1, poly => 0x1EDC6F41, cont => 0);
    $d->add($_[0]);
    return $d->digest;
}

# split_codecs(\@codecs) -> (\@array_to_array, $array_to_bytes, \@bytes_to_bytes)
# 並びの規則(配列 → 配列 が 0 個以上、配列 → バイト列 がちょうど 1 個、バイト列 → バイト列 が 0 個以上)を検査する
sub split_codecs {
    my ($codecs, $where) = @_;
    $where //= 'zarr.json';
    my (@aa, $ab, @bb);
    for my $c (@$codecs) {
        my $n = $c->{name};
        if ($AA{$n}) {
            croak "$where: array-to-array codec '$n' after the array-to-bytes codec" if $ab;
            push @aa, $c;
        } elsif ($AB{$n}) {
            croak "$where: more than one array-to-bytes codec" if $ab;
            $ab = $c;
        } elsif ($BB{$n}) {
            croak "$where: bytes-to-bytes codec '$n' before the array-to-bytes codec" unless $ab;
            push @bb, $c;
        } elsif ($n eq 'sharding_indexed') {
            croak "$where: sharding (sharding_indexed) is not supported yet";
        } else {
            croak "$where: codec '$n' is not supported";
        }
    }
    croak "$where: no array-to-bytes codec (e.g. 'bytes')" unless $ab;
    croak "$where: codec 'zstd' needs Compress::Stream::Zstd (with IO::Compress::Zstd)"
        if grep { $_->{name} eq 'zstd' } @bb and !have_zstd();
    return (\@aa, $ab, \@bb);
}

# decode_bytes(\@bb, $bytes) -> $bytes。@bb は zarr.json の順(書くときの順)で渡し、逆順に戻す
sub decode_bytes {
    my ($bb, $s, $where) = @_;
    $where //= 'chunk';
    for my $c (reverse @$bb) {
        my $n = $c->{name};
        if ($n eq 'gzip') {
            my $out;
            gunzip(\$s => \$out) or croak "$where: gzip: $GunzipError";
            $s = $out;
        } elsif ($n eq 'zstd') {
            my $out = Compress::Stream::Zstd::decompress($s);
            if (!defined $out) {    # 中身の長さが枠に書かれていないフレーム
                my $d = Compress::Stream::Zstd::Decompressor->new;
                $out = $d->decompress($s);
                croak "$where: zstd: cannot decompress" unless defined $out;
            }
            $s = $out;
        } elsif ($n eq 'crc32c') {
            croak "$where: crc32c: chunk shorter than 4 bytes" if length($s) < 4;
            my $got = unpack('V', substr($s, -4, 4, ''));
            my $want = _crc32c($s);
            croak sprintf("%s: crc32c mismatch (stored %08x, computed %08x)", $where, $got, $want)
                unless $got == $want;
        }
    }
    return $s;
}

# encode_bytes(\@bb, $bytes) -> $bytes(zarr.json の順にかける)
sub encode_bytes {
    my ($bb, $s) = @_;
    for my $c (@$bb) {
        my $n = $c->{name};
        my $cf = $c->{configuration} // {};
        if ($n eq 'gzip') {
            my $out;
            gzip(\$s => \$out, -Level => $cf->{level} // 5, Minimal => 1)
                or croak "gzip: $GzipError";
            $s = $out;
        } elsif ($n eq 'zstd') {
            my $level = $cf->{level} // 0;
            if ($cf->{checksum}) {
                # Compress::Stream::Zstd は ZSTD_c_checksumFlag を export しないので、zstd.h の値(201)を渡す
                require Compress::Stream::Zstd::Compressor;
                my $z = Compress::Stream::Zstd::Compressor->new($level);
                $z->set_parameter(201, 1);
                $s = $z->compress($s) . $z->end;
            } else {
                $s = Compress::Stream::Zstd::compress($s, $level);
            }
            croak "zstd: compression failed" unless defined $s;
        } elsif ($n eq 'crc32c') {
            $s .= pack('V', _crc32c($s));
        }
    }
    return $s;
}

1;

__END__

=head1 NAME

PDL::IO::Zarr::Codec - Zarr v3 codec pipeline (gzip, zstd, crc32c) on byte strings, without PDL

=cut
