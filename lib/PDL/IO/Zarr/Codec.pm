package PDL::IO::Zarr::Codec;

# Sorts out the codecs of Zarr v3, and does the bytes -> bytes codecs (gzip, zstd, crc32c).
# Does not depend on PDL (the file layer). array -> array (transpose) and array -> bytes (bytes)
# are done with PDL in PDL::IO::Zarr.

use strict;
use warnings;
use Carp qw(croak);
use IO::Compress::Gzip qw(gzip $GzipError);
use Compress::Zlib ();

our $VERSION = '0.041';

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

# CRC-32C when there is no Digest::CRC. Table lookup, 4 bytes at a time (slicing-by-4). crc32 of zlib has another polynomial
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
    # 64 kB at a time, to keep the list from unpack small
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
# Checks the order (0 or more array -> array, exactly 1 array -> bytes, 0 or more bytes -> bytes)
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

# sharding(\@codecs, \@shard_shape) -> checked hash; undef unless codecs is a single sharding_indexed
#   chunk_shape (shape of the inner chunk, C order), per (inner chunks per shard, C order), n (their product),
#   codecs (of the inner chunks, the array of zarr.json as it is), index_bb (bytes -> bytes codecs of the index),
#   index_endian, index_size (bytes of the encoded index), index_at_end (1 or 0)
# Spec: the shard shape is a multiple of the inner chunk shape. The index is uint64 (offset, nbytes) of shape (per..., 2),
# both 2^64-1 for an empty chunk. The output size of index_codecs must be fixed (only bytes and crc32c are accepted)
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

our $EMPTY = 18446744073709551615;    # 2^64-1: an empty inner chunk

# decode_index($sh, $bytes) -> [offset, nbytes, offset, nbytes, ...] (C order of the inner chunks).
# offset is undef for an empty chunk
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

# encode_index($sh, \@pairs) -> bytes. @pairs has the same form as in decode_index (undef for empty)
sub encode_index {
    my ($sh, $v) = @_;
    my @w = @$v;
    for (my $i = 0; $i < @w; $i += 2) {
        @w[$i, $i + 1] = ($EMPTY, $EMPTY) unless defined $w[$i];
    }
    return encode_bytes($sh->{index_bb}, pack($sh->{index_endian} eq 'little' ? 'Q<*' : 'Q>*', @w));
}

# decode_bytes(\@bb, $bytes) -> $bytes. @bb is given in zarr.json order (the order of writing) and undone in reverse
sub decode_bytes {
    my ($bb, $s, $where) = @_;
    $where //= 'chunk';
    for my $c (reverse @$bb) {
        my $n = $c->{name};
        if ($n eq 'gzip') {
            # memGunzip is faster than IO::Uncompress::Gunzip (1.26 ms against 1.86 ms for a chunk of 320 KB).
            # It checks the CRC and length at the end and returns undef if broken. It modifies its argument, so pass a copy
            my $in = $s;
            my $out = Compress::Zlib::memGunzip($in);
            croak "$where: gzip: " . ($Compress::Zlib::gzerrno || 'cannot decompress') unless defined $out;
            $s = $out;
        } elsif ($n eq 'zstd') {
            my $out = Compress::Stream::Zstd::decompress($s);
            if (!defined $out) {    # a frame that does not state the size of its content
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

# encode_bytes(\@bb, $bytes) -> $bytes (applied in zarr.json order)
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
                # Compress::Stream::Zstd does not export ZSTD_c_checksumFlag, so pass its value in zstd.h (201)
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
