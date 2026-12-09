package PDL::IO::Zarr;

# Zarr v3 の配列を PDL の ndarray として読み書きする(配列の層)。
# ファイルの層(zarr.json・圧縮・保存先)は PDL::IO::Zarr::Meta / ::Codec / ::Store で、PDL に依存しない。
#
# 次元の向き: PDL の dims は Zarr の shape の逆順。Zarr の shape (N, 32) の配列は PDL の (32, N) になる。
# メモリ上の並びは同じなので、チャンクのバイト列は並べ替えずにそのまま ndarray の中身になる。
# この モジュールの API の引数(chunks・dimension_names・読み出す範囲)は、すべて PDL の次元の順で渡す。

use strict;
use warnings;
use Carp qw(croak);
use Config;
use PDL::Lite;
use PDL::Core qw(pdl zeroes);
use PDL::Types ();
use PDL::IO::Misc ();
use JSON::PP ();
use PDL::IO::Zarr::Meta;
use PDL::IO::Zarr::Codec;
use PDL::IO::Zarr::Store;
use Exporter 'import';

our $VERSION = '0.01';
our @EXPORT_OK = qw(rzarr wzarr);
our %EXPORT_TAGS = (Func => \@EXPORT_OK);

my $NATIVE = ($Config{byteorder} =~ /^1234/) ? 'little' : 'big';

# 同じ幅の符号なし整数(エンディアンの入れ替えに使う。bswap は複素数型では正しく動かない)
my %UINT_OF_SIZE = (2 => 'ushort', 4 => 'ulong', 8 => 'ulonglong');
my %BSWAP = (2 => \&PDL::bswap2, 4 => \&PDL::bswap4, 8 => \&PDL::bswap8);

sub _type { PDL::Type->new($_[0]) }

# ---------------------------------------------------------------- 開く

sub open {
    my ($class, $path) = @_;
    my $store = PDL::IO::Zarr::Store->new($path);
    my $text = $store->get('zarr.json');
    croak "$path: no zarr.json (not a Zarr v3 array)" unless defined $text;
    my $m = PDL::IO::Zarr::Meta::parse($text, "$path/zarr.json");
    my ($aa, $ab, $bb) = PDL::IO::Zarr::Codec::split_codecs($m->{codecs}, "$path/zarr.json");
    my $self = bless { path => $path, store => $store, meta => $m,
                       aa => $aa, ab => $ab, bb => $bb }, $class;
    $self->{endian} = $self->_bytes_endian($ab);
    $self->{fill} = PDL::IO::Zarr::Meta::decode_fill($m, "$path/zarr.json");
    return $self;
}

sub _bytes_endian {
    my ($self, $ab) = @_;
    my $e = ($ab->{configuration} // {})->{endian};
    if (!defined $e) {
        croak "$self->{path}/zarr.json: the bytes codec needs 'endian' for $self->{meta}{data_type}"
            if $self->{meta}{itemsize} / $self->{meta}{ncomp} > 1;
        return $NATIVE;
    }
    croak "$self->{path}/zarr.json: bytes endian '$e' is not 'little' or 'big'" unless $e eq 'little' || $e eq 'big';
    return $e;
}

# PDL の次元の順
sub dims            { reverse @{ $_[0]{meta}{shape} } }
sub chunk_dims      { reverse @{ $_[0]{meta}{chunk_shape} } }
sub dimension_names { my $d = $_[0]{meta}{dimension_names}; $d ? reverse(@$d) : () }
sub type            { _type($_[0]{meta}{pdl_type}) }
sub data_type       { $_[0]{meta}{data_type} }
sub attributes      { $_[0]{meta}{attributes} }
sub fill_value      { $_[0]{fill} }
sub codecs          { $_[0]{meta}{codecs} }
sub path            { $_[0]{path} }

# ---------------------------------------------------------------- 範囲

# 範囲の指定を [lo, hi](両端を含む)の並びにする。PDL の次元の順。
#   文字列: PDL の slice と同じ書き方の一部 ':'・'a:b'・'a:'・':b'・'a'・'(a)'(負は末尾から数える。
#           '(a)' はその次元を落とす)。書いていない後ろの次元は全体
#   配列リファレンス: [[lo, hi], undef, ...](undef は全体)
sub _ranges {
    my ($self, $spec) = @_;
    my @dims = $self->dims;
    my (@r, @drop);
    my @items;
    if (!defined $spec) { @items = () }
    elsif (ref($spec) eq 'ARRAY') { @items = @$spec }
    else { @items = split /,/, $spec, -1; @items = () if $spec eq '' }
    croak "too many dimensions in the range ('" . (ref $spec ? 'array' : $spec) . "' for " . @dims . " dims)"
        if @items > @dims;
    for my $d (0 .. $#dims) {
        my $n = $dims[$d];
        my $it = $items[$d];
        my ($lo, $hi) = (0, $n - 1);
        if (ref($it) eq 'ARRAY') {
            ($lo, $hi) = @$it;
        } elsif (defined $it) {
            (my $s = $it) =~ s/\s+//g;
            if ($s eq '' || $s eq ':') {
            } elsif ($s =~ /^\((-?\d+)\)$/) {
                $lo = $hi = $1; push @drop, $d;
            } elsif ($s =~ /^(-?\d+)?:(-?\d+)?$/) {
                $lo = $1 // 0; $hi = $2 // $n - 1;
            } elsif ($s =~ /^-?\d+$/) {
                $lo = $hi = $s;
            } else {
                croak "cannot read range '$it' (use 'a:b', 'a', '(a)' or ':'; steps are not supported)";
            }
        }
        $lo += $n if $lo < 0;
        $hi += $n if $hi < 0;
        croak "range [$lo, $hi] is outside dim $d (size $n)" if $lo < 0 || $hi >= $n || $lo > $hi;
        push @r, [$lo, $hi];
    }
    return (\@r, \@drop);
}

# ---------------------------------------------------------------- 読み出し

# read($spec) -> ndarray。$spec は _ranges を参照。省略すると全体
sub read {
    my ($self, $spec) = @_;
    my $m = $self->{meta};
    my ($r, $drop) = $self->_ranges($spec);
    my @pc = $self->chunk_dims;
    my $nd = @pc;
    my $out = $self->_filled($m->{pdl_type}, map { $_->[1] - $_->[0] + 1 } @$r);

    if ($nd == 0) {    # 0 次元
        my $c = $self->_read_chunk([]);
        $out .= $c if defined $c;
        return $out;
    }
    # PDL の次元ごとのチャンクの添字の範囲
    my @ci = map { [int($r->[$_][0] / $pc[$_]), int($r->[$_][1] / $pc[$_])] } 0 .. $nd - 1;
    my @idx = map { $_->[0] } @ci;
    while (1) {
        my $chunk = $self->_read_chunk(\@idx);
        if (defined $chunk) {
            my (@cs, @os);
            for my $d (0 .. $nd - 1) {
                my $s = $idx[$d] * $pc[$d];
                my $lo = $r->[$d][0] > $s ? $r->[$d][0] : $s;
                my $e = $s + $pc[$d] - 1;
                my $hi = $r->[$d][1] < $e ? $r->[$d][1] : $e;
                push @cs, ($lo - $s) . ':' . ($hi - $s);
                push @os, ($lo - $r->[$d][0]) . ':' . ($hi - $r->[$d][0]);
            }
            $out->slice(join ',', @os) .= $chunk->slice(join ',', @cs);
        }
        # 次のチャンク(PDL の dim 0 = Zarr の最後の次元 が一番速く回る)
        my $d = 0;
        while ($d < $nd) {
            last if ++$idx[$d] <= $ci[$d][1];
            $idx[$d] = $ci[$d][0];
            $d++;
        }
        last if $d == $nd;
    }
    if (@$drop) {
        my %dr = map { $_ => 1 } @$drop;
        $out = $out->slice(join ',', map { $dr{$_} ? '(0)' : ':' } 0 .. $nd - 1)->sever;
    }
    return $out;
}

# 型 $pt、次元 @dims の ndarray を fill_value で埋めて作る
sub _filled {
    my ($self, $pt, @dims) = @_;
    my $out = zeroes(_type($pt), @dims);
    my $f = $self->{fill};
    if (ref $f) {
        $out .= PDL::czip($f->[0], $f->[1]) unless $f->[0] == 0 && $f->[1] == 0;
    } elsif (!($f == 0)) {    # NaN もここに入る
        $out .= _scalar(_type($pt), $f);
    }
    return $out;
}

# 1 要素の ndarray(64 ビットの整数を double を通さずに作る)
sub _scalar {
    my ($t, $v) = @_;
    my $name = "$t";
    if ($name eq 'longlong' || $name eq 'ulonglong') {
        my $p = zeroes($t, 1);
        ${ $p->get_dataref } = pack($name eq 'longlong' ? 'q' : 'Q', $v);
        $p->upd_data;
        return $p->slice('(0)');
    }
    return pdl($t, $v);
}

# チャンク(PDL の次元の順の添字)を読み、PDL の次元の順の ndarray で返す。ファイルが無ければ undef
sub _read_chunk {
    my ($self, $pidx) = @_;
    my $m = $self->{meta};
    my $key = PDL::IO::Zarr::Meta::chunk_key($m, reverse @$pidx);
    my $bytes = $self->{store}->get($key);
    return undef unless defined $bytes;
    my $where = "$self->{path}/$key";
    $bytes = PDL::IO::Zarr::Codec::decode_bytes($self->{bb}, $bytes, $where);

    # 配列 → 配列 の各段の形(C 順)
    my @shapes = ([@{ $m->{chunk_shape} }]);
    my @orders;
    for my $c (@{ $self->{aa} }) {
        my $o = _transpose_order($c, scalar @{ $shapes[-1] }, $where);
        push @orders, $o;
        push @shapes, [@{ $shapes[-1] }[@$o]];
    }
    my @cshape = @{ $shapes[-1] };
    my $n = 1; $n *= $_ for @cshape;
    my $want = $n * $m->{itemsize};
    croak "$where: decoded chunk has " . length($bytes) . " bytes, expected $want" unless length($bytes) == $want;

    my $p = _from_bytes($bytes, $m, $self->{endian}, reverse @cshape);
    # 転置を逆順に戻す
    for my $o (reverse @orders) {
        my $k = @$o;
        my @perm;
        $perm[$k - 1 - $o->[$k - 1 - $_]] = $_ for 0 .. $k - 1;
        $p = $p->reorder(@perm);
    }
    return $p;
}

sub _transpose_order {
    my ($c, $k, $where) = @_;
    my $o = ($c->{configuration} // {})->{order};
    croak "$where: transpose codec without order" unless defined $o;
    return [0 .. $k - 1] if !ref $o && $o eq 'C';
    return [reverse 0 .. $k - 1] if !ref $o && $o eq 'F';
    croak "$where: transpose order must be a permutation of 0.." . ($k - 1)
        unless ref($o) eq 'ARRAY' && @$o == $k && join(',', sort { $a <=> $b } @$o) eq join(',', 0 .. $k - 1);
    return [@$o];
}

# バイト列(エンディアン $e)から、型 $m->{pdl_type}、次元 @dims の ndarray を作る
sub _from_bytes {
    my ($bytes, $m, $e, @dims) = @_;
    my $half = $m->{itemsize} / $m->{ncomp};
    if ($e ne $NATIVE && $half > 1) {
        my $u = zeroes(_type($UINT_OF_SIZE{$half}), length($bytes) / $half);
        ${ $u->get_dataref } = $bytes;
        $u->upd_data;
        $BSWAP{$half}->($u);
        $bytes = ${ $u->get_dataref };
    }
    my $p = zeroes(_type($m->{pdl_type}), @dims);
    ${ $p->get_dataref } = $bytes;
    $p->upd_data;
    return $p;
}

# ndarray(物理的な、PDL の次元の順)から、エンディアン $e のバイト列を作る
sub _to_bytes {
    my ($p, $m, $e) = @_;
    my $half = $m->{itemsize} / $m->{ncomp};
    my $bytes = ${ $p->get_dataref };
    if ($e ne $NATIVE && $half > 1) {
        my $u = zeroes(_type($UINT_OF_SIZE{$half}), length($bytes) / $half);
        ${ $u->get_dataref } = $bytes;
        $u->upd_data;
        $BSWAP{$half}->($u);
        $bytes = ${ $u->get_dataref };
    }
    return $bytes;
}

# ---------------------------------------------------------------- 書き込み

my %COMPRESSOR = (
    zstd => sub { { name => 'zstd', configuration => { level => $_[0] // 0, checksum => ($_[1] ? JSON::PP::true : JSON::PP::false) } } },
    gzip => sub { { name => 'gzip', configuration => { level => $_[0] // 5 } } },
);

# write($class, $pdl, $path, %opt)。オプションは wzarr を参照
sub write {
    my ($class, $x, $path, %o) = @_;
    croak "write: first argument must be an ndarray" unless ref($x) && eval { $x->isa('PDL') };
    my %known = map { $_ => 1 } qw(chunks compressor level checksum crc32c endian transpose codecs
                                   fill_value dimension_names attributes overwrite skip_fill_chunks data_type);
    for (keys %o) { croak "write: unknown option '$_'" unless $known{$_} }

    my @pd = $x->dims;
    my $nd = @pd;
    my $tname = "" . $x->type;
    my $dt = $o{data_type} // $PDL::IO::Zarr::Meta::DTYPE_OF_PDL{$tname};
    croak "write: PDL type '$tname' has no Zarr data_type" unless $dt && $PDL::IO::Zarr::Meta::DTYPE{$dt};
    croak "write: data_type '$dt' does not match the ndarray type '$tname'"
        unless $PDL::IO::Zarr::Meta::DTYPE{$dt}[0] eq $tname;

    my @pc = defined $o{chunks} ? @{ $o{chunks} } : _default_chunks($x);
    croak "write: chunks has " . @pc . " entries, the ndarray has $nd dims" unless @pc == $nd;
    for (0 .. $nd - 1) {
        croak "write: chunks must be positive integers" unless $pc[$_] =~ /^\d+$/ && $pc[$_] > 0;
    }

    my $endian = $o{endian} // 'little';
    croak "write: endian must be 'little' or 'big'" unless $endian eq 'little' || $endian eq 'big';
    my @codecs;
    if ($o{codecs}) {
        @codecs = @{ $o{codecs} };
    } else {
        if ($o{transpose}) {
            croak "write: transpose must be a list of $nd C-order axes" unless ref($o{transpose}) eq 'ARRAY';
            push @codecs, { name => 'transpose', configuration => { order => [map { 0 + $_ } @{ $o{transpose} }] } };
        }
        push @codecs, { name => 'bytes', configuration => { endian => $endian } };
        my $comp = $o{compressor} // (PDL::IO::Zarr::Codec::have_zstd() ? 'zstd' : 'gzip');
        if ($comp ne 'none') {
            croak "write: compressor '$comp' is not supported (zstd, gzip, none)" unless $COMPRESSOR{$comp};
            push @codecs, $COMPRESSOR{$comp}->($o{level}, $o{checksum});
        }
        push @codecs, { name => 'crc32c' } if $o{crc32c};
    }
    my $dn = $o{dimension_names};
    croak "write: dimension_names has the wrong length" if $dn && @$dn != $nd;

    my $store = PDL::IO::Zarr::Store->new($path);
    if ($store->exists('zarr.json')) {
        croak "write: $path already holds a Zarr array (pass overwrite => 1)" unless $o{overwrite};
        $store->clear_array;
    }
    my $json = PDL::IO::Zarr::Meta::to_json(
        shape => [reverse @pd], chunk_shape => [reverse @pc], data_type => $dt,
        fill_value => $o{fill_value} // 0, codecs => \@codecs,
        attributes => $o{attributes}, dimension_names => $dn ? [reverse @$dn] : undef,
    );
    # 書いたものを読む側と同じ経路で検査し、その結果で書く
    my $m = PDL::IO::Zarr::Meta::parse($json, "$path/zarr.json");
    my ($aa, $ab, $bb) = PDL::IO::Zarr::Codec::split_codecs($m->{codecs}, "$path/zarr.json");
    my $self = bless { path => $path, store => $store, meta => $m, aa => $aa, ab => $ab, bb => $bb }, $class;
    $self->{endian} = $self->_bytes_endian($ab);
    $self->{fill} = PDL::IO::Zarr::Meta::decode_fill($m, "$path/zarr.json");
    my $fillchunk = $self->_filled($m->{pdl_type}, @pc);
    my @orders = map { _transpose_order($_, $nd, "$path/zarr.json") } @$aa;

    $store->set('zarr.json', $json);
    return $self if grep { $_ == 0 } @pd;

    my @nc = map { int(($pd[$_] + $pc[$_] - 1) / $pc[$_]) } 0 .. $nd - 1;
    my @idx = (0) x $nd;
    while (1) {
        my (@sl, $edge);
        for my $d (0 .. $nd - 1) {
            my $s = $idx[$d] * $pc[$d];
            my $e = $s + $pc[$d] - 1;
            if ($e >= $pd[$d]) { $e = $pd[$d] - 1; $edge = 1 }
            push @sl, "$s:$e";
        }
        my $part = $nd ? $x->slice(join ',', @sl) : $x;
        my ($c, $fresh);
        if ($edge) {    # 端の欠けたチャンクは fill_value で埋めた全体の大きさで書く
            $c = $fillchunk->copy;
            $c->slice(join ',', map { "0:" . ($part->dim($_) - 1) } 0 .. $nd - 1) .= $part;
            $fresh = 1;
        } else {
            $c = $part;
        }
        unless ($o{skip_fill_chunks} && _all_equal($c, $fillchunk)) {
            for my $ord (@orders) {
                my $k = @$ord;
                $c = $c->reorder(map { $k - 1 - $ord->[$k - 1 - $_] } 0 .. $k - 1);
                $fresh = 0;
            }
            $c = $c->copy unless $fresh;    # スライスのままではバイト列を取れない
            my $bytes = PDL::IO::Zarr::Codec::encode_bytes($bb, _to_bytes($c, $m, $self->{endian}));
            $store->set(PDL::IO::Zarr::Meta::chunk_key($m, reverse @idx), $bytes);
        }
        my $d = 0;
        while ($d < $nd) {
            last if ++$idx[$d] < $nc[$d];
            $idx[$d] = 0;
            $d++;
        }
        last if $d == $nd;
    }
    return $self;
}

sub _all_equal {
    my ($c, $f) = @_;
    my $eq = ($c == $f);
    $eq = $eq | (($c != $c) & ($f != $f)) unless $c->type->integer;    # NaN の fill_value
    return $eq->min->sclr ? 1 : 0;
}

# 既定のチャンク: 最後の次元(脳波の (ch, 時間) なら時間)を約 256 KiB ごとに切り、ほかの次元は全体
sub _default_chunks {
    my ($x) = @_;
    my @d = $x->dims;
    return () unless @d;
    my $row = PDL::Core::howbig($x->get_datatype);
    $row *= $_ for @d[0 .. $#d - 1];
    my $len = int(262144 / ($row || 1)) || 1;
    $len = $d[-1] if $len > $d[-1];
    $len = 1 if $len < 1;
    return (@d[0 .. $#d - 1], $len);
}

# ---------------------------------------------------------------- 関数

sub rzarr {
    my ($path, $spec) = @_;
    my $z = __PACKAGE__->open($path);
    my $x = $z->read($spec);
    $x->hdr->{zarr} = { attributes => $z->attributes, dimension_names => [$z->dimension_names],
                        chunks => [$z->chunk_dims] };
    return $x;
}

sub wzarr {
    my ($x, $path, %o) = @_;
    __PACKAGE__->write($x, $path, %o);
    return;
}

1;

__END__

=head1 NAME

PDL::IO::Zarr - read and write Zarr v3 arrays as PDL ndarrays

=head1 SYNOPSIS

  use PDL;
  use PDL::IO::Zarr qw(rzarr wzarr);

  # EEG of dims (32, N): 32 channels, PDL dim 1 is time. Chunks of 10 s x all channels at 500 Hz
  wzarr($eeg, 'night.zarr', chunks => [32, 5000], compressor => 'gzip',
        dimension_names => ['channel', 'time'],
        attributes => { sampling_rate_hz => 500, units => 'uV' });

  my $all = rzarr('night.zarr');                    # whole array
  my $win = rzarr('night.zarr', ':,15000:29999');   # a time window; reads only the chunks it touches

  my $z = PDL::IO::Zarr->open('night.zarr');
  print join(',', $z->dims), "\n";                  # in PDL dim order
  my $ch3 = $z->read('(3),0:4999');                 # channel 3, first 10 s, channel dim dropped

=head1 DESCRIPTION

Reads and writes Zarr format 3 arrays in the layout written and read by Python's zarr 3.x.

PDL dims are the Zarr shape reversed. The memory layout is the same, so chunk bytes become
ndarray data without reordering. Every dimension-ordered argument of this module
(C<chunks>, C<dimension_names>, read ranges) is given in PDL dim order; F<zarr.json> stores
them in Zarr order (reversed).

Data types: bool (read as byte), int8 to int64, uint8 to uint64, float32, float64, complex64,
complex128. Codecs: C<bytes> (little or big endian), C<transpose>, C<gzip>, C<zstd>
(needs L<Compress::Stream::Zstd>), C<crc32c> (needs L<Digest::CRC>). Chunk key encodings
C<default> (separator C</> or C<.>) and C<v2>. Partial edge chunks, and C<fill_value> for
chunks with no file. Not handled: sharding, Zarr format 2, groups.

The layers that do not need PDL (metadata, codecs on byte strings, the directory store) are
L<PDL::IO::Zarr::Meta>, L<PDL::IO::Zarr::Codec> and L<PDL::IO::Zarr::Store>.

=head1 FUNCTIONS

=head2 rzarr($path [, $range])

Reads an array. C<$range> uses part of the PDL slice syntax, comma-separated in PDL dim order:
C<':'>, C<'a:b'>, C<'a:'>, C<':b'>, C<'a'>, C<'(a)'> (drops the dim); negative indices count
from the end; dims not given are read whole. It may also be an array ref of C<[lo, hi]> pairs
(C<undef> for a whole dim). Only the chunks inside the range are read. The result's
C<< hdr->{zarr} >> holds C<attributes>, C<dimension_names> and C<chunks> (PDL dim order).

=head2 wzarr($pdl, $path, %opt)

  chunks           chunk size in PDL dim order. Default: the last dim cut into pieces of
                   about 256 KiB, the other dims whole
  compressor       'zstd' (default when Compress::Stream::Zstd is installed, else 'gzip'),
                   'gzip' or 'none'
  level            compression level (zstd default 0, gzip default 5)
  checksum         add a checksum to the zstd frames
  crc32c           append the crc32c codec (needs Digest::CRC)
  endian           'little' (default) or 'big'
  transpose        order of a transpose codec, as Zarr (C-order) axes
  codecs           the codec list itself, in the zarr.json form (overrides the options above)
  fill_value       default 0; complex as [re, im]
  dimension_names  names in PDL dim order
  attributes       hash of attributes
  skip_fill_chunks do not write chunks that are entirely fill_value
  overwrite        remove an existing array at $path first

=head1 METHODS

C<< PDL::IO::Zarr->open($path) >>, C<read($range)>, C<dims>, C<chunk_dims>,
C<dimension_names>, C<type>, C<data_type>, C<attributes>, C<fill_value>, C<codecs>, C<path>.
C<< PDL::IO::Zarr->write($pdl, $path, %opt) >> is C<wzarr> returning the opened object.

=head1 SEE ALSO

Zarr v3 specification: L<https://zarr-specs.readthedocs.io/en/latest/v3/core/index.html>

=cut
