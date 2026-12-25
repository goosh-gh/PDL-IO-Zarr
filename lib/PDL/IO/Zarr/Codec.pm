package PDL::IO::Zarr::Codec;

# Zarr v3 のコーデックの振り分けと、バイト列 → バイト列のコーデック(gzip・zstd・crc32c)。
# PDL に依存しない(ファイルの層)。配列 → 配列(transpose)と配列 → バイト列(bytes)は
# PDL::IO::Zarr の側で PDL を使って処理する。

use strict;
use warnings;
use Carp qw(croak);
use IO::Compress::Gzip qw(gzip $GzipError);
use Compress::Zlib ();

our $VERSION = '0.04';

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
    return _crc32c_perl($_[0]) unless $HAVE_CRC;
    my $d = Digest::CRC->new(width => 32, init => 0xffffffff, xorout => 0xffffffff,
                             refin => 1, refout => 1, poly => 0x1EDC6F41, cont => 0);
    $d->add($_[0]);
    return $d->digest;
}

# Digest::CRC が無いときの CRC-32C。4 バイトずつ表を引く(slicing-by-4)。zlib の crc32 は多項式が違うので使えない
my @CRC_T;
sub _crc32c_perl {
    if (!@CRC_T) {
        my @t = map { my $c = $_; $c = $c & 1 ? ($c >> 1) ^ 0x82F63B78 : $c >> 1 for 1 .. 8; $c } 0 .. 255;
        push @CRC_T, \@t;
        push @CRC_T, [map { $t[$_ & 255] ^ ($_ >> 8) } @{ $CRC_T[-1] }] for 1 .. 3;
    }
    my ($t0, $t1, $t2, $t3) = @CRC_T;
    my $n = length $_[0];
    my $c = 0xFFFFFFFF;
    # unpack の一覧が大きくならないよう、64 kB ずつ
    for (my $o = 0; $o < $n; $o += 65536) {
        my $s = substr($_[0], $o, 65536);
        my $tail = length($s) % 4 ? substr($s, -(length($s) % 4), length($s) % 4, '') : '';
        for my $w (unpack 'V*', $s) {
            $c ^= $w;
            $c = $t3->[$c & 255] ^ $t2->[($c >> 8) & 255] ^ $t1->[($c >> 16) & 255] ^ $t0->[$c >> 24];
        }
        $c = $t0->[($c ^ $_) & 255] ^ ($c >> 8) for unpack 'C*', $tail;
    }
    return $c ^ 0xFFFFFFFF;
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
            croak "$where: sharding_indexed must be the only codec of the array (nested sharding is not supported)";
        } else {
            croak "$where: codec '$n' is not supported";
        }
    }
    croak "$where: no array-to-bytes codec (e.g. 'bytes')" unless $ab;
    croak "$where: codec 'zstd' needs Compress::Stream::Zstd (with IO::Compress::Zstd)"
        if grep { $_->{name} eq 'zstd' } @bb and !have_zstd();
    return (\@aa, $ab, \@bb);
}

# sharding(\@codecs, \@shard_shape) -> 検査済みのハッシュ。codecs が sharding_indexed 1 個でなければ undef
#   chunk_shape(内側のチャンクの形、C 順)、per(シャードあたりの内側のチャンクの数、C 順)、n(その積)、
#   codecs(内側のチャンクのコーデック、zarr.json の配列のまま)、index_bb(インデックスのバイト列 → バイト列)、
#   index_endian、index_size(符号化したインデックスのバイト数)、index_at_end(1 か 0)
# 仕様: シャードの形は内側のチャンクの形で割り切れる。インデックスは (per..., 2) の uint64(offset, nbytes)で、
# 空のチャンクは両方 2^64-1。index_codecs の出力の長さは決まっていなければならない(bytes と crc32c だけを受け付ける)
sub sharding {
    my ($codecs, $shard_shape, $where) = @_;
    $where //= 'zarr.json';
    my @sh = grep { $_->{name} eq 'sharding_indexed' } @$codecs;
    return undef unless @sh;
    croak "$where: sharding_indexed must be the only codec of the array (other codecs around it are not supported)"
        unless @$codecs == 1;
    my $cf = $sh[0]{configuration} // {};
    my $cs = $cf->{chunk_shape};
    croak "$where: sharding_indexed needs chunk_shape with " . @$shard_shape . " positive integers"
        unless ref($cs) eq 'ARRAY' && @$cs == @$shard_shape && !grep { !defined || ref || !/^\d+$/ || $_ == 0 } @$cs;
    my @per;
    for my $d (0 .. $#$cs) {
        croak "$where: shard shape [@$shard_shape] is not divisible by the inner chunk shape [@$cs]"
            if $shard_shape->[$d] % $cs->[$d];
        push @per, $shard_shape->[$d] / $cs->[$d];
    }
    my $n = 1; $n *= $_ for @per;
    my $inner = $cf->{codecs};
    croak "$where: sharding_indexed needs a non-empty codecs list" unless ref($inner) eq 'ARRAY' && @$inner;
    for my $c (@$inner) {
        croak "$where: each inner codec must be an object with a name" unless ref($c) eq 'HASH' && defined $c->{name};
    }
    my $ic = $cf->{index_codecs} // [{ name => 'bytes', configuration => { endian => 'little' } }, { name => 'crc32c' }];
    croak "$where: index_codecs must be a list" unless ref($ic) eq 'ARRAY' && @$ic;
    croak "$where: index_codecs must start with 'bytes'" unless ref($ic->[0]) eq 'HASH' && ($ic->[0]{name} // '') eq 'bytes';
    my $ie = ($ic->[0]{configuration} // {})->{endian} // 'little';
    croak "$where: index bytes endian '$ie' is not 'little' or 'big'" unless $ie eq 'little' || $ie eq 'big';
    my @ibb = @$ic[1 .. $#$ic];
    my $isize = 16 * $n;
    for my $c (@ibb) {
        my $nm = ref($c) eq 'HASH' ? ($c->{name} // '') : '';
        croak "$where: index codec '$nm' is not supported (only bytes and crc32c)" unless $nm eq 'crc32c';
        $isize += 4;
    }
    my $loc = $cf->{index_location} // 'end';
    croak "$where: index_location '$loc' is not 'start' or 'end'" unless $loc eq 'start' || $loc eq 'end';
    return { chunk_shape => [@$cs], per => \@per, n => $n, codecs => $inner,
             index_bb => \@ibb, index_endian => $ie, index_size => $isize, index_at_end => ($loc eq 'end' ? 1 : 0) };
}

our $EMPTY = 18446744073709551615;    # 2^64-1: 空の内側のチャンク

# decode_index($sh, $bytes) -> [offset, nbytes, offset, nbytes, ...](内側のチャンクの C 順)。
# 空のチャンクは offset が undef
sub decode_index {
    my ($sh, $s, $where) = @_;
    croak "$where: shard index has " . length($s) . " bytes, expected $sh->{index_size}"
        unless length($s) == $sh->{index_size};
    $s = decode_bytes($sh->{index_bb}, $s, "$where (shard index)");
    my @v = unpack($sh->{index_endian} eq 'little' ? 'Q<*' : 'Q>*', $s);
    for (my $i = 0; $i < @v; $i += 2) {
        if ($v[$i] == $EMPTY && $v[$i + 1] == $EMPTY) { $v[$i] = undef }
    }
    return \@v;
}

# encode_index($sh, \@pairs) -> バイト列。@pairs は decode_index と同じ形(空は undef)
sub encode_index {
    my ($sh, $v) = @_;
    my @w = @$v;
    for (my $i = 0; $i < @w; $i += 2) {
        @w[$i, $i + 1] = ($EMPTY, $EMPTY) unless defined $w[$i];
    }
    return encode_bytes($sh->{index_bb}, pack($sh->{index_endian} eq 'little' ? 'Q<*' : 'Q>*', @w));
}

# decode_bytes(\@bb, $bytes) -> $bytes。@bb は zarr.json の順(書くときの順)で渡し、逆順に戻す
sub decode_bytes {
    my ($bb, $s, $where) = @_;
    $where //= 'chunk';
    for my $c (reverse @$bb) {
        my $n = $c->{name};
        if ($n eq 'gzip') {
            # memGunzip は IO::Uncompress::Gunzip より速い(320 KB のチャンクで 1.26 ms 対 1.86 ms)。
            # 末尾の CRC と長さを確かめ、壊れていれば undef を返す。引数を書き換えるので写しを渡す
            my $in = $s;
            my $out = Compress::Zlib::memGunzip($in);
            croak "$where: gzip: " . ($Compress::Zlib::gzerrno || 'cannot decompress') unless defined $out;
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
