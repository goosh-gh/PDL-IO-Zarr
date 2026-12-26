package PDL::IO::Zarr;

# Reads and writes Zarr v3 arrays as PDL ndarrays (the array layer).
# The file layer (zarr.json, compression, store) is PDL::IO::Zarr::Meta / ::Codec / ::Store, which do not depend on PDL.
#
# Order of the dims: PDL dims are the Zarr shape reversed. A Zarr array of shape (N, 32) is (32, N) in PDL.
# The memory layout is the same, so the bytes of a chunk become the data of an ndarray without reordering.
# The arguments of this module's API (chunks, dimension_names, read ranges) are all given in PDL dim order.

use strict;
use warnings;
use utf8;    # for the Japanese key names in the regexes below
use Carp qw(croak carp);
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

our $VERSION = '0.042';
our @EXPORT_OK = qw(rzarr wzarr);
our %EXPORT_TAGS = (Func => \@EXPORT_OK);

my $NATIVE = ($Config{byteorder} =~ /^1234/) ? 'little' : 'big';

# unsigned integer type of the same width (used to swap the byte order; bswap does not work correctly on complex types)
my %UINT_OF_SIZE = (2 => 'ushort', 4 => 'ulong', 8 => 'ulonglong');
my %BSWAP = (2 => \&PDL::bswap2, 4 => \&PDL::bswap4, 8 => \&PDL::bswap8);

sub _type { PDL::Type->new($_[0]) }

# ---------------------------------------------------------------- open

sub open {
    my ($class, $path) = @_;
    my $store = PDL::IO::Zarr::Store->new($path);
    my $text = $store->get('zarr.json');
    croak "$path: no zarr.json (not a Zarr v3 array)" unless defined $text;
    my $m = PDL::IO::Zarr::Meta::parse($text, "$path/zarr.json");
    my $self = bless { path => $path, store => $store, meta => $m }, $class;
    $self->_setup("$path/zarr.json");
    return $self;
}

# Sort out the codecs. With shards (sharding_indexed), the inner chunk is the unit of reading and writing (cshape)
sub _setup {
    my ($self, $where) = @_;
    my $m = $self->{meta};
    my $sh = PDL::IO::Zarr::Codec::sharding($m->{codecs}, $m->{chunk_shape}, $where);
    $self->{shard} = $sh;
    $self->{cshape} = $sh ? $sh->{chunk_shape} : $m->{chunk_shape};
    @{$self}{qw(aa ab bb)} = PDL::IO::Zarr::Codec::split_codecs($sh ? $sh->{codecs} : $m->{codecs}, $where);
    $self->{endian} = $self->_bytes_endian($self->{ab});
    $self->{fill} = PDL::IO::Zarr::Meta::decode_fill($m, $where);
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

# in PDL dim order
sub dims            { reverse @{ $_[0]{meta}{shape} } }
sub chunk_dims      { reverse @{ $_[0]{cshape} } }    # the inner chunk when sharded
sub shard_dims      { $_[0]{shard} ? reverse(@{ $_[0]{meta}{chunk_shape} }) : () }
sub dimension_names { my $d = $_[0]{meta}{dimension_names}; $d ? reverse(@$d) : () }
sub type            { _type($_[0]{meta}{pdl_type}) }
sub data_type       { $_[0]{meta}{data_type} }
sub attributes      { $_[0]{meta}{attributes} }
sub fill_value      { $_[0]{fill} }
sub codecs          { $_[0]{meta}{codecs} }
sub path            { $_[0]{path} }

# ---------------------------------------------------------------- ranges

# Turns a range into a list of [lo, hi] (both inclusive), in PDL dim order.
#   string: part of the PDL slice syntax, ':', 'a:b', 'a:', ':b', 'a', '(a)' (negative counts from the end;
#           '(a)' drops the dim). Trailing dims not given are read whole
#   array ref: [[lo, hi], undef, ...] (undef is the whole dim)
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

# ---------------------------------------------------------------- reading

# read($spec) -> ndarray. See _ranges for $spec; without it, the whole array
sub read {
    my ($self, $spec) = @_;
    my $m = $self->{meta};
    my ($r, $drop) = $self->_ranges($spec);
    my @pc = $self->chunk_dims;
    my $nd = @pc;
    my $out = $self->_filled($m->{pdl_type}, map { $_->[1] - $_->[0] + 1 } @$r);
    delete $self->{_shard_cache};

    if ($nd == 0) {    # 0 dims
        my $c = $self->_read_chunk([]);
        $out .= $c if defined $c;
        delete $self->{_shard_cache};
        return $out;
    }
    # range of chunk indices in each PDL dim
    my @ci = map { [int($r->[$_][0] / $pc[$_]), int($r->[$_][1] / $pc[$_])] } 0 .. $nd - 1;
    my @idx = map { $_->[0] } @ci;
    # If there is no transpose, the bytes of a chunk are already the PDL memory layout, and the range covers
    # exactly one chunk in every dim but the last (e.g. a time window of all channels from chunks of all channels
    # x time), the part to copy is contiguous in both chunk and output: copy the bytes without making an ndarray
    my @od = $out->dims;
    my $direct = !@{ $self->{aa} } && ($self->{endian} eq $NATIVE || $m->{itemsize} / $m->{ncomp} == 1);
    for my $d (0 .. $nd - 2) {
        $direct &&= $od[$d] == $pc[$d] && $r->[$d][0] % $pc[$d] == 0;
    }
    my $L = $nd - 1;
    my $row = $m->{itemsize}; $row *= $pc[$_] for 0 .. $nd - 2;    # bytes per index of the last dim
    my $outref = $direct ? $out->get_dataref : undef;
    while (1) {
        my (@lo, @hi, @s);
        for my $d (0 .. $nd - 1) {
            $s[$d] = $idx[$d] * $pc[$d];
            my $e = $s[$d] + $pc[$d] - 1;
            $lo[$d] = $r->[$d][0] > $s[$d] ? $r->[$d][0] : $s[$d];
            $hi[$d] = $r->[$d][1] < $e ? $r->[$d][1] : $e;
        }
        if ($direct) {
            my ($bytes, $where) = $self->_chunk_bytes(\@idx);
            if (defined $bytes) {
                $bytes = PDL::IO::Zarr::Codec::decode_bytes($self->{bb}, $bytes, $where);
                croak "$where: decoded chunk has " . length($bytes) . " bytes, expected " . $row * $pc[$L]
                    unless length($bytes) == $row * $pc[$L];
                substr($$outref, ($lo[$L] - $r->[$L][0]) * $row, ($hi[$L] - $lo[$L] + 1) * $row)
                    = substr($bytes, ($lo[$L] - $s[$L]) * $row, ($hi[$L] - $lo[$L] + 1) * $row);
            }
        } else {
            my $chunk = $self->_read_chunk(\@idx);
            $out->slice(join ',', map { ($lo[$_] - $r->[$_][0]) . ':' . ($hi[$_] - $r->[$_][0]) } 0 .. $nd - 1)
                .= $chunk->slice(join ',', map { ($lo[$_] - $s[$_]) . ':' . ($hi[$_] - $s[$_]) } 0 .. $nd - 1)
                if defined $chunk;
        }
        # next chunk (PDL dim 0 = the last Zarr dim runs fastest)
        my $d = 0;
        while ($d < $nd) {
            last if ++$idx[$d] <= $ci[$d][1];
            $idx[$d] = $ci[$d][0];
            $d++;
        }
        last if $d == $nd;
    }
    $out->upd_data if $direct;
    delete $self->{_shard_cache};    # closes the shard file
    if (@$drop) {
        my %dr = map { $_ => 1 } @$drop;
        $out = $out->slice(join ',', map { $dr{$_} ? '(0)' : ':' } 0 .. $nd - 1)->sever;
    }
    return $out;
}

# Makes an ndarray of type $pt and dims @dims, filled with fill_value
sub _filled {
    my ($self, $pt, @dims) = @_;
    my $out = zeroes(_type($pt), @dims);
    my $f = $self->{fill};
    if (ref $f) {
        $out .= PDL::czip($f->[0], $f->[1]) unless $f->[0] == 0 && $f->[1] == 0;
    } elsif (!($f == 0)) {    # NaN also comes here
        $out .= _scalar(_type($pt), $f);
    }
    return $out;
}

# ndarray of one element (makes 64-bit integers without going through double)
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

# Reads a chunk (index in PDL dim order) and returns an ndarray in PDL dim order; undef if there is no file
sub _read_chunk {
    my ($self, $pidx) = @_;
    my $m = $self->{meta};
    my ($bytes, $where) = $self->_chunk_bytes($pidx);
    return undef unless defined $bytes;
    $bytes = PDL::IO::Zarr::Codec::decode_bytes($self->{bb}, $bytes, $where);

    # shape at each array -> array step (C order)
    my @shapes = ([@{ $self->{cshape} }]);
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
    # undo the transposes in reverse order
    for my $o (reverse @orders) {
        my $k = @$o;
        my @perm;
        $perm[$k - 1 - $o->[$k - 1 - $_]] = $_ for 0 .. $k - 1;
        $p = $p->reorder(@perm);
    }
    return $p;
}

# Encoded bytes of a chunk (index in PDL dim order), and its location for error messages. (undef, location) if missing
# With shards, reads the shard index (reused while the shard stays the same), then only the byte range of the inner chunk
sub _chunk_bytes {
    my ($self, $pidx) = @_;
    my $m = $self->{meta};
    my $sh = $self->{shard};
    unless ($sh) {
        my $key = PDL::IO::Zarr::Meta::chunk_key($m, reverse @$pidx);
        return ($self->{store}->get($key), "$self->{path}/$key");
    }
    my @per = reverse @{ $sh->{per} };    # in PDL dim order
    my @sidx;
    my ($lin, $stride) = (0, 1);
    for my $d (0 .. $#$pidx) {            # C-order serial number of the inner chunk: PDL dim 0 runs fastest
        my $s = int($pidx->[$d] / $per[$d]);
        push @sidx, $s;
        $lin += ($pidx->[$d] - $s * $per[$d]) * $stride;
        $stride *= $per[$d];
    }
    my $key = PDL::IO::Zarr::Meta::chunk_key($m, reverse @sidx);
    my $where = "$self->{path}/$key";
    my $c = $self->{_shard_cache};
    unless ($c && $c->{key} eq $key) {
        my $rd = $self->{store}->reader($key);
        $c = $self->{_shard_cache} = { key => $key, reader => $rd };
        if ($rd) {
            my $isz = $sh->{index_size};
            croak "$where: shard has " . $rd->size . " bytes, less than its index ($isz)" if $rd->size < $isz;
            my $ib = $rd->read_at($sh->{index_at_end} ? $rd->size - $isz : 0, $isz);
            $c->{index} = PDL::IO::Zarr::Codec::decode_index($sh, $ib, $where);
        }
    }
    return (undef, $where) unless $c->{reader};
    my ($off, $nb) = @{ $c->{index} }[2 * $lin, 2 * $lin + 1];
    return (undef, $where) unless defined $off;
    return ($c->{reader}->read_at($off, $nb), "$where (inner chunk $lin)");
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

# Makes an ndarray of type $m->{pdl_type} and dims @dims from bytes of endianness $e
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

# Makes bytes of endianness $e from an ndarray (physical, in PDL dim order)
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

# ---------------------------------------------------------------- writing

my %COMPRESSOR = (
    zstd => sub { { name => 'zstd', configuration => { level => $_[0] // 0, checksum => ($_[1] ? JSON::PP::true : JSON::PP::false) } } },
    gzip => sub { { name => 'gzip', configuration => { level => $_[0] // 5 } } },
);

# write($class, $pdl, $path, %opt). See wzarr for the options
sub write {
    my ($class, $x, $path, %o) = @_;
    croak "write: first argument must be an ndarray" unless ref($x) && eval { $x->isa('PDL') };
    my %known = map { $_ => 1 } qw(chunks shards index_location index_crc32c compressor level checksum crc32c
                                   endian transpose codecs fill_value dimension_names attributes overwrite
                                   skip_fill_chunks data_type hdr keep_private);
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
    my @ps;
    if (defined $o{shards}) {
        croak "write: shards must be an array ref" unless ref($o{shards}) eq 'ARRAY';
        @ps = @{ $o{shards} };
        croak "write: shards has " . @ps . " entries, the ndarray has $nd dims" unless @ps == $nd;
        for (0 .. $nd - 1) {
            croak "write: shards must be positive integers" unless $ps[$_] =~ /^\d+$/ && $ps[$_] > 0;
            croak "write: shards [@ps] must be multiples of chunks [@pc] in every dim" if $ps[$_] % $pc[$_];
        }
    } else {
        croak "write: index_location and index_crc32c need shards"
            if defined $o{index_location} || defined $o{index_crc32c};
    }

    my $endian = $o{endian} // 'little';
    croak "write: endian must be 'little' or 'big'" unless $endian eq 'little' || $endian eq 'big';
    my @codecs;
    if ($o{codecs}) {
        @codecs = @{ $o{codecs} };    # with shards, the codecs of the inner chunks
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
    my @grid = @pc;    # chunk_grid of zarr.json (the shard shape when sharded)
    if (@ps) {
        my $loc = $o{index_location} // 'end';
        croak "write: index_location must be 'end' or 'start'" unless $loc eq 'end' || $loc eq 'start';
        my @ic = ({ name => 'bytes', configuration => { endian => 'little' } });
        push @ic, { name => 'crc32c' } if $o{index_crc32c} // 1;
        @codecs = ({ name => 'sharding_indexed', configuration => {
            chunk_shape => [map { 0 + $_ } reverse @pc], codecs => [@codecs], index_codecs => \@ic,
            index_location => $loc } });
        @grid = @ps;
    }
    my $dn = $o{dimension_names};
    croak "write: dimension_names has the wrong length" if $dn && @$dn != $nd;

    # Merge the header of the ndarray and attributes (attributes wins for the same key).
    # Personal information is masked. The header of a FITS file (it has SIMPLE or XTENSION) is written as it is
    my %attr = $o{hdr} // 1 ? _hdr_attributes($x) : ();
    my $kp = $o{keep_private} // 0;
    my @kinds = qw(name birthdate id path);
    croak "write: keep_private must be 0, 1 or an array ref of @kinds" unless ref($kp) eq 'ARRAY' || $kp =~ /^[01]?$/;
    my %keep = map { $_ => 1 } ref($kp) eq 'ARRAY' ? @$kp : $kp ? @kinds : ();
    for my $k (sort keys %keep) {
        croak "write: keep_private '$k' is not one of @kinds" unless grep { $_ eq $k } @kinds;
    }
    %attr = %{ _mask_private(\%attr, \%keep) } unless exists $attr{SIMPLE} || exists $attr{XTENSION};
    if (defined $o{attributes}) {
        croak "write: attributes must be a hash ref" unless ref($o{attributes}) eq 'HASH';
        for my $k (sort keys %{ $o{attributes} }) {
            my $why = _not_json($o{attributes}{$k});
            croak "write: attribute '$k' cannot be stored: $why" if $why;
        }
        %attr = (%attr, %{ _mask_private($o{attributes}, \%keep) });
    }

    my ($store, $old) = (PDL::IO::Zarr::Store->new($path));
    if ($store->exists('zarr.json')) {
        croak "write: $path already holds a Zarr array (pass overwrite => 1)" unless $o{overwrite};
        $old = 1;
    }
    my $json = PDL::IO::Zarr::Meta::to_json(
        shape => [reverse @pd], chunk_shape => [reverse @grid], data_type => $dt,
        fill_value => $o{fill_value} // 0, codecs => \@codecs,
        attributes => \%attr, dimension_names => $dn ? [reverse @$dn] : undef,
    );
    # Check what will be written through the same path as reading, and write with the result
    my $m = PDL::IO::Zarr::Meta::parse($json, "$path/zarr.json");
    my $self = bless { path => $path, store => $store, meta => $m }, $class;
    $self->_setup("$path/zarr.json");
    my $sh = $self->{shard};
    my $fillchunk = $self->_filled($m->{pdl_type}, @pc);
    my @orders = map { _transpose_order($_, $nd, "$path/zarr.json") } @{ $self->{aa} };
    my $enc = sub { $self->_encode_chunk($x, $_[0], \@pc, \@pd, $fillchunk, \@orders, $o{skip_fill_chunks}) };

    $store->clear_array if $old;    # remove the old array only after all arguments have been checked
    $store->set('zarr.json', $json);
    return $self if grep { $_ == 0 } @pd;

    my @nc = map { int(($pd[$_] + $grid[$_] - 1) / $grid[$_]) } 0 .. $nd - 1;
    if (!$sh) {
        _odometer(\@nc, sub {
            my $bytes = $enc->($_[0]);
            $store->set(PDL::IO::Zarr::Meta::chunk_key($m, reverse @{ $_[0] }), $bytes) if defined $bytes;
        });
        return $self;
    }
    # Shards: put the inner chunks in C order (PDL dim 0 fastest) and add the index
    my @per = reverse @{ $sh->{per} };
    _odometer(\@nc, sub {
        my ($sidx) = @_;
        # Collect the inner chunks in an array and write them one after another without joining (no string as large as a shard)
        my ($off, @parts, @pairs) = (0);
        _odometer(\@per, sub {
            my $bytes = $enc->([map { $sidx->[$_] * $per[$_] + $_[0][$_] } 0 .. $nd - 1]);
            if (defined $bytes) {
                push @pairs, $off, length($bytes);
                $off += length($bytes);
                push @parts, $bytes;
            } else {
                push @pairs, undef, undef;
            }
        });
        return unless @parts;    # a shard with nothing in it has no file
        unless ($sh->{index_at_end}) {
            for (my $i = 0; $i < @pairs; $i += 2) { $pairs[$i] += $sh->{index_size} if defined $pairs[$i] }
        }
        my $ib = PDL::IO::Zarr::Codec::encode_index($sh, \@pairs);
        $store->set_parts(PDL::IO::Zarr::Meta::chunk_key($m, reverse @$sidx),
                          $sh->{index_at_end} ? [@parts, $ib] : [$ib, @parts]);
    });
    return $self;
}

# The part of the ndarray's header that goes into the attributes of zarr.json. hdr->{zarr} is what rzarr says about
# the file, so it is not written. A value that JSON cannot hold is left out with a warning; the data are still written
sub _hdr_attributes {
    my ($x) = @_;
    my $h = $x->gethdr or return;
    my %a;
    for my $k (sort keys %$h) {    # this also turns the tied hash of Astro::FITS::Header into a plain hash
        next if $k eq 'zarr';
        my $v = $h->{$k};
        if (my $why = _not_json($v)) { carp "write: hdr key '$k' is left out: $why"; next }
        $a{$k} = $v;
    }
    return %a;
}

# Returns a copy with personal information masked (the original hash is not changed). Masks the kinds not in %$keep:
#   name       names (PatientName, subject_name, first_name, ...)                -> '#### ####'
#   birthdate  dates of birth (PatientBirthDate, birthdate, dob, ...)            -> '####'
#   id         patient numbers (PatientID, MRN, ...). subject_id and participant_id only when they
#              have 5 or more digits in a row (study codes such as S01 are kept)  -> '####'
#   path       file locations (keys such as file and path, text with an absolute path)  -> left out, with the key
# The Japanese names of these keys are matched too. For subject and patient strings see _private_subject.
# Upper and lower case and separators in the keys do not matter
my %MASK = (name => '#### ####', birthdate => '####', id => '####');
my $PERSON = qr/(?:patient|subject|participant)s?/;
my %PRIVATE_KEY = (
    name => qr/^(?:$PERSON(?:full|first|last|middle|family|given|birth|mothers?birth)?names?
                 |other${PERSON}names?|(?:full|first|last|middle|family|given)names?|00100010
                 |(?:患者|被験者|被検者)?(?:氏名|名前|姓名)|(?:患者|被験者|被検者)名)$/x,
    birthdate => qr/^(?:$PERSON?(?:birth(?:date|day|time)?|dateofbirth|dob)|0010003[02]
                 |(?:患者|被験者|被検者)?(?:生年月日|誕生日))$/x,
    id => qr/^(?:(?:other)?patients?(?:ids?|numbers?|nos?|codes?)|hospital(?:id|number|no)|mrn
                 |medicalrecord(?:number|no|id)|00100020|(?:患者|カルテ|診察券)(?:番号|id))$/x,
);
my $CODE_KEY = qr/^(?:subject|participant)s?(?:ids?|numbers?|nos?|codes?)$/;
my $PATH_KEY = qr/(?:^|_)(?:file|path|filename|filepath|basename|dir|directory|dirname|folder)s?$/;

sub _mask_private {
    my ($v, $keep, $path) = (@_[0, 1], $_[2] // '');
    return [map { _mask_private($_, $keep, $path) } @$v] if ref($v) eq 'ARRAY';
    return $v unless ref($v) eq 'HASH';
    my $in_person = $path =~ m{(?:^|/)$PERSON(?:[_ ]?info)?$}i;
    my %out;
    for my $k (sort keys %$v) {
        my $x = $v->{$k};
        my $where = length $path ? "$path/$k" : $k;
        my $c = "$k";
        utf8::decode($c) unless $c =~ /[^\x00-\xff]/;
        (my $words = $c) =~ s/(?<=[a-z0-9])(?=[A-Z])|[\s.\-]+/_/g;    # SourceFile -> source_file
        ($c = lc $c) =~ s/[\s_.\-']+//g;
        if (!$keep->{path} && (lc($words) =~ $PATH_KEY ? _any_text($x) : _any_text($x, \&_is_path))) {
            carp "write: '$where' is left out: it is a file path (keep_private => ['path'] keeps it)";
            next;
        }
        my ($kind) = grep { $c =~ $PRIVATE_KEY{$_} } sort keys %PRIVATE_KEY;
        $kind //= 'name' if $in_person && $c eq 'name';
        $kind //= 'id' if $c =~ $CODE_KEY && _any_text($x, sub { $_[0] =~ /\d{5}/ });
        my $new = $kind ? ($keep->{$kind} ? $x : _mask_all($x, $MASK{$kind}))
                : $c =~ /^$PERSON$/ && defined $x && !ref $x ? _private_subject($x, $keep, $c =~ /^patient/)
                : _mask_private($x, $keep, $where);
        # tell that it was masked (without showing the original value)
        carp "write: '$where' holds personal information and is masked (see keep_private)"
            if ($kind || !ref $new) && _flat($new) ne _flat($x);
        $out{$k} = $new;
    }
    return \%out;
}

# Joins the values in a hash or array into one string (to compare before and after masking)
sub _flat {
    my ($v) = @_;
    return join "\0", map { _flat($_) } @$v if ref($v) eq 'ARRAY';
    return join "\0", map { _flat($v->{$_}) } sort keys %$v if ref($v) eq 'HASH';
    return $v // '';
}

# Is there a non-empty string that satisfies $test, in a string or in an array (does not look inside hashes)?
sub _any_text {
    my ($v, $test) = @_;
    if (ref($v) eq 'ARRAY') { for (@$v) { return 1 if _any_text($_, $test) } return 0 }
    return 0 if !defined $v || ref $v || $v eq '';
    return $test ? ($test->($v) ? 1 : 0) : 1;
}

# Does it contain an absolute path: /a/b, ~/a, C:\a, file:// (a / inside a URL does not count)?
sub _is_path { $_[0] =~ m{(?:^|[\s"'=,;(\[])(?:/[^/\s]+/[^/\s]|~[\w.\-]*/|[A-Za-z]:[\\/]|\\\\\w)|file://}i }

sub _mask_all {
    my ($v, $mask) = @_;
    return [map { _mask_all($_, $mask) } @$v] if ref($v) eq 'ARRAY';
    return { map { $_ => _mask_all($v->{$_}, $mask) } keys %$v } if ref($v) eq 'HASH';
    # empty values, the 'X' of EDF+ and already anonymized values stay as they are
    return $v if !defined $v || ref $v || $v =~ m{^\s*(?:x|n/?a|anon\w*|[#*]+(?:\s+[#*]+)*)?\s*$}i;
    return $mask;
}

# A subject or patient string. The EDF+ form 'code sex birthdate name' is masked field by field. What looks like a
# code (has a digit and no space) is taken as a code, anything else as a possible name
sub _private_subject {
    my ($v, $keep, $patient) = @_;
    my $code = sub {
        return $_[0] if $keep->{id} || !($patient || $_[0] =~ /\d{5}/);
        return _mask_all($_[0], $MASK{id});
    };
    if ($v =~ /^(\S+) ([MFX]) (\d\d-[A-Za-z]{3}-\d{4}|X|#+) (#+ #+|\S+)( .*)?$/) {
        my ($id, $sex, $birth, $name, $rest) = ($1, $2, $3, $4, $5 // '');
        $birth = _mask_all($birth, $MASK{birthdate}) unless $keep->{birthdate};
        $name = _mask_all($name, $MASK{name}) unless $keep->{name};
        return join(' ', $code->($id), $sex, $birth, $name) . $rest;
    }
    return $code->($v) if $v =~ /^\S*\d\S*$/;
    return $keep->{name} ? $v : _mask_all($v, $MASK{name});
}

# The reason why a value cannot be written as JSON, or undef if it can
sub _not_json {
    my ($v, $depth) = (@_, 0);
    return undef unless defined $v;
    return 'nested too deeply' if $depth > 100;
    my $r = ref $v;
    if ($r eq 'HASH' || $r eq 'ARRAY') {
        for ($r eq 'HASH' ? values %$v : @$v) { my $why = _not_json($_, $depth + 1); return $why if $why }
        return undef;
    }
    return undef if JSON::PP::is_bool($v);
    return 'it is an ndarray (use ->sclr or ->unpdl)' if $r && eval { $v->isa('PDL') };
    return "it is a $r reference" if $r;
    # a numeric NaN or inf becomes an unquoted nan or inf, which is not valid JSON (the string 'NaN' can be written)
    return 'it is NaN or infinite' if JSON::PP->new->allow_nonref->encode($v) =~ /^-?(?:nan|inf)/i;
    return undef;
}

# _odometer(\@n, $cb): calls $cb->(\@idx) for every index, PDL dim 0 fastest (with 0 dims, once with [])
sub _odometer {
    my ($n, $cb) = @_;
    my $nd = @$n;
    my @idx = (0) x $nd;
    while (1) {
        $cb->([@idx]);
        my $d = 0;
        while ($d < $nd) {
            last if ++$idx[$d] < $n->[$d];
            $idx[$d] = 0;
            $d++;
        }
        last if $d == $nd;
    }
}

# Encoded bytes of the chunk at $idx (PDL dim order). undef if it is outside the array, or only fill_value with skip
sub _encode_chunk {
    my ($self, $x, $idx, $pc, $pd, $fillchunk, $orders, $skip) = @_;
    my $nd = @$pd;
    my (@sl, $edge);
    for my $d (0 .. $nd - 1) {
        my $s = $idx->[$d] * $pc->[$d];
        return undef if $s >= $pd->[$d];    # an inner chunk of the shard that is outside the array
        my $e = $s + $pc->[$d] - 1;
        if ($e >= $pd->[$d]) { $e = $pd->[$d] - 1; $edge = 1 }
        push @sl, "$s:$e";
    }
    my $part = $nd ? $x->slice(join ',', @sl) : $x;
    my ($c, $fresh);
    if ($edge) {    # a partial edge chunk is written at full size, padded with fill_value
        $c = $fillchunk->copy;
        $c->slice(join ',', map { "0:" . ($part->dim($_) - 1) } 0 .. $nd - 1) .= $part;
        $fresh = 1;
    } else {
        $c = $part;
    }
    return undef if $skip && _all_equal($c, $fillchunk);
    for my $ord (@$orders) {
        my $k = @$ord;
        $c = $c->reorder(map { $k - 1 - $ord->[$k - 1 - $_] } 0 .. $k - 1);
        $fresh = 0;
    }
    $c = $c->copy unless $fresh;    # the bytes cannot be taken from a slice as it is
    return PDL::IO::Zarr::Codec::encode_bytes($self->{bb}, _to_bytes($c, $self->{meta}, $self->{endian}));
}

sub _all_equal {
    my ($c, $f) = @_;
    my $eq = ($c == $f);
    $eq = $eq | (($c != $c) & ($f != $f)) unless $c->type->integer;    # for a fill_value of NaN
    return $eq->min->sclr ? 1 : 0;
}

# Default chunks: the last dim (time, for EEG of dims (ch, time)) cut into about 256 KiB, the other dims whole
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

# ---------------------------------------------------------------- functions

sub rzarr {
    my ($path, $spec) = @_;
    my $z = __PACKAGE__->open($path);
    my $x = $z->read($spec);
    # The attributes become the header as they are (with FITS keys, t_fits of PDL::Transform and others can use it)
    $x->sethdr({ %{ $z->attributes },
                 zarr => { attributes => $z->attributes, dimension_names => [$z->dimension_names],
                           chunks => [$z->chunk_dims], shards => [$z->shard_dims] } });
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

  # the same chunks packed into shards of 600 s (one file per shard instead of one per chunk)
  wzarr($eeg, 'night_sharded.zarr', chunks => [32, 5000], shards => [32, 300000], compressor => 'gzip');

=head1 DESCRIPTION

Reads and writes Zarr format 3 arrays in the layout written and read by Python's zarr 3.x.

PDL dims are the Zarr shape reversed. The memory layout is the same, so chunk bytes become
ndarray data without reordering. Every dimension-ordered argument of this module
(C<chunks>, C<dimension_names>, read ranges) is given in PDL dim order; F<zarr.json> stores
them in Zarr order (reversed).

Data types: bool (read as byte), int8 to int64, uint8 to uint64, float32, float64, complex64,
complex128. Codecs: C<bytes> (little or big endian), C<transpose>, C<gzip>, C<zstd>
(needs L<Compress::Stream::Zstd>), C<crc32c> (faster with L<Digest::CRC>). Chunk key encodings
C<default> (separator C</> or C<.>) and C<v2>. Partial edge chunks, and C<fill_value> for
chunks with no file.

Sharding (C<sharding_indexed> as the only codec of the array): the inner chunks are the
unit of reading, and a read takes the shard index (at the end or the start of the shard,
C<bytes> with or without C<crc32c>) and then only the byte ranges of the inner chunks it
needs. Empty inner chunks and missing shard files read as C<fill_value>. Not handled:
other codecs around C<sharding_indexed>, nested sharding, Zarr format 2, groups.

When the bytes of a chunk are already the memory layout of the ndarray (no C<transpose>,
native byte order or one-byte types) and a read range covers exactly one chunk in every dim
but the last (all channels x a time window, with chunks of all channels), the decoded chunk
bytes are copied into the result without making an ndarray of the chunk.

F<zarr.json> is parsed with L<Cpanel::JSON::XS> when it is installed, else with L<JSON::PP>
(set the environment variable C<PDL_IO_ZARR_JSON=pp> to use L<JSON::PP>).

The layers that do not need PDL (metadata, codecs on byte strings, the directory store) are
L<PDL::IO::Zarr::Meta>, L<PDL::IO::Zarr::Codec> and L<PDL::IO::Zarr::Store>.

=head1 FUNCTIONS

=head2 rzarr

=for ref

Read a Zarr v3 array, whole or a range of it, into an ndarray.

  my $x = rzarr($path);
  my $x = rzarr($path, $range);

Only the chunks inside the range are read. C<$range> uses part of the PDL slice syntax, comma-separated in PDL dim order:
C<':'>, C<'a:b'>, C<'a:'>, C<':b'>, C<'a'>, C<'(a)'> (drops the dim); negative indices count
from the end; dims not given are read whole. It may also be an array ref of C<[lo, hi]> pairs
(C<undef> for a whole dim).

The attributes of the array become the header of the result (C<< $x->hdr->{units} >>), and
C<< hdr->{zarr} >> holds what the file says: C<attributes>, C<dimension_names>, C<chunks> and
C<shards> (PDL dim order; C<chunks> is the inner chunk of a sharded array, C<shards> is empty
for an unsharded one). See L</HEADERS AND UNITS>.

=head2 wzarr

=for ref

Write an ndarray as a Zarr v3 array, in chunks and optionally shards.

  wzarr($pdl, $path);
  wzarr($pdl, $path, %opt);

The options are:

  chunks           chunk size in PDL dim order. Default: the last dim cut into pieces of
                   about 256 KiB, the other dims whole
  shards           shard size in PDL dim order, a multiple of chunks in every dim. Writes
                   one file per shard (codec sharding_indexed); the chunks become its inner
                   chunks, written in C order. Inner chunks outside the array are left empty,
                   and a shard with no inner chunk written has no file
  index_location   'end' (default) or 'start': where the shard index goes
  index_crc32c     add crc32c to the shard index (default 1, as zarr-python)
  compressor       'zstd' (default when Compress::Stream::Zstd is installed, else 'gzip'),
                   'gzip' or 'none'
  level            compression level (zstd default 0, gzip default 5)
  checksum         add a checksum to the zstd frames
  crc32c           append the crc32c codec (faster with Digest::CRC)
  endian           'little' (default) or 'big'
  transpose        order of a transpose codec, as Zarr (C-order) axes
  codecs           the codec list itself, in the zarr.json form (overrides the options above;
                   with shards, the codecs of the inner chunks)
  fill_value       default 0; complex as [re, im]
  dimension_names  names in PDL dim order
  hdr              write the header of the ndarray as attributes (default 1; 0 to leave it out)
  keep_private     personal information is masked by default (see PERSONAL INFORMATION
                   below). 1 keeps all of it; ['name'], ['birthdate'], ['id'], ['path'] or
                   several of these keep only those kinds
  attributes       hash of attributes, added to those from the header; for the same key,
                   the value given here is written. Non-ASCII text (names and values, also in
                   dimension_names) may be character strings (use utf8) or UTF-8 bytes; both
                   are stored as the same JSON text and read back as character strings
  skip_fill_chunks do not write chunks that are entirely fill_value
  overwrite        remove an existing array at $path first

=head1 HEADERS AND UNITS

C<wzarr> writes the header of the ndarray (L<PDL::Core/hdr>) into the attributes of the array,
key by key, and C<rzarr> makes the attributes the header again. Units, a sampling rate or a FITS
header therefore survive writing and reading, and other Zarr software sees them as ordinary
attributes:

  $eeg->hdr->{units} = 'uV';
  wzarr($eeg, 'night.zarr');
  print rzarr('night.zarr')->hdr->{units};          # uV

  # FITS keywords, with the units of the axes: PDL::Transform can use them after reading
  my $im = rfits('image.fits');
  wzarr($im, 'image.zarr');
  my $t = t_fits(rzarr('image.zarr'));              # CRPIXn, CRVALn, CDELTn, CUNITn, ...

No key has a special meaning to this module, except that C<< hdr->{zarr} >> is not written: it
describes the file that was read. (An attribute named C<zarr> is found in
C<< hdr->{zarr}{attributes} >>.) C<dimension_names>, C<chunks> and C<shards> are not taken from
it; give them to C<wzarr>.

FITS numbers its axes in PDL dim order, so C<CUNIT1> belongs to PDL dim 0, which is the last
axis of the array in Python.

When only a range is read, the header is still that of the whole array, as it is for a slice of
an ndarray with C<hdrcpy> set. For FITS coordinates, subtract the start of the range from
C<CRPIXn>:

  my $win = rzarr('image.zarr', ':,100:199');
  $win->hdr->{CRPIX2} -= 100;

Values are strings, numbers, booleans, C<undef>, and arrays and hashes of these. A header key with
another value (an ndarray, a code reference, a number that is NaN or infinite) is left out with a
warning; in C<attributes> it is an error. Strings stay strings: C<rfits> returns numbers such as
C<CDELT1> as strings, and they are written as strings.

=head1 PERSONAL INFORMATION

By default C<wzarr> does not write the personal information it recognizes in the header and in
C<attributes>, at any depth:

  kind        keys, for example                          written as
  name        PatientName, subject_name, first_name      #### ####
  birthdate   PatientBirthDate, birthdate, dob           ####
  id          PatientID, patient_number, MRN             ####
  path        file, SourceFile, _bids_file, and any      left out, with its key
              text holding an absolute path

Upper and lower case and separators in the keys do not matter. Each masked value gives a warning
that does not show it. The header of the ndarray in memory is not changed.

Codes used in a study (C<S01>, C<sub-012>) under C<subject>, C<subject_id> or C<participant_id>
are kept, unless they contain five or more digits in a row, which are taken as a patient number.
A string under C<subject> or C<patient> in the EDF+ form C<code sex birthdate name> is masked
field by field, and text there that is not a code is taken as a name.

C<keep_private> keeps what is needed:

  wzarr($x, $path, keep_private => ['id']);             # patient numbers are written
  wzarr($x, $path, keep_private => ['id', 'path']);
  wzarr($x, $path, keep_private => 1);                  # everything is written

The header of a FITS file (with the keyword C<SIMPLE> or C<XTENSION>) is written as it is.

The keys decide, so this is not a complete anonymization: names inside other text, relative
paths under other keys, dates of recording, age and sex are written as they are.

=head1 METHODS

=head2 open

=for ref

Open a Zarr v3 array for reading and return an object.

  my $z = PDL::IO::Zarr->open($path);

Only F<zarr.json> is read. Dies when C<$path> holds no Zarr v3 array, or one that this module
cannot read.

=head2 read

=for ref

Read the array of the object, whole or a range of it, into an ndarray.

  my $x = $z->read;
  my $x = $z->read($range);

C<$range> is that of L</rzarr>. The header of the result is empty; the attributes are in
L</attributes>.

=head2 write

=for ref

Write an ndarray as a Zarr v3 array and return the object, as from C<open>.

  my $z = PDL::IO::Zarr->write($pdl, $path);
  my $z = PDL::IO::Zarr->write($pdl, $path, %opt);

The options are those of L</wzarr>.

=head2 dims

=for ref

The dims of the Zarr array, as a list in PDL dim order.

  my @dims = $z->dims;

=head2 chunk_dims

=for ref

The chunk size of the Zarr array, as a list in PDL dim order.

  my @chunk = $z->chunk_dims;

For a sharded array this is the inner chunk, the unit of reading.

=head2 shard_dims

=for ref

The shard size of the Zarr array, as a list in PDL dim order; empty when it is not sharded.

  my @shard = $z->shard_dims;

=head2 dimension_names

=for ref

The dimension names of the Zarr array, as a list in PDL dim order; empty when it has none.

  my @names = $z->dimension_names;

A dim without a name is C<undef>.

=head2 type

=for ref

The PDL type of the ndarrays read from the Zarr array.

  my $type = $z->type;     # a PDL::Type, such as float

=head2 data_type

=for ref

The Zarr data type of the array, as written in F<zarr.json>.

  my $dt = $z->data_type;  # 'float32'

=head2 attributes

=for ref

The attributes of the Zarr array, as a hash ref.

  my $units = $z->attributes->{units};

=head2 fill_value

=for ref

The value that chunks with no file read as.

  my $fill = $z->fill_value;

A number, or C<[re, im]> for a complex array.

=head2 codecs

=for ref

The codec list of the Zarr array, as an array ref in the F<zarr.json> form.

  print join(' ', map { $_->{name} } @{ $z->codecs }), "\n";    # bytes gzip

For a sharded array it has one entry, C<sharding_indexed>, and the codecs of the inner chunks
are in its C<configuration>.

=head2 path

=for ref

The path of the Zarr array, as given to C<open> or C<write>.

  my $path = $z->path;

=head1 SEE ALSO

Zarr v3 specification: L<https://zarr-specs.readthedocs.io/en/latest/v3/core/index.html>

=head1 AUTHOR

goosh_cpan E<lt>goosh@cpan.orgE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 by goosh_cpan.

This is free software; you can redistribute it and/or modify it under the same terms as the
Perl 5 programming language system itself. See the file F<LICENSE>.

=cut
