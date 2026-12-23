# wzarr で書いて rzarr で読み戻す。全型・コーデックの組み合わせ・端の欠けたチャンク・fill_value・
# skip_fill_chunks・zarr.json の向き(PDL の逆順)・crc32c の破損の検出(否定対照)を確かめる。
use strict;
use warnings;
use Test::More;
use Test::PDL qw(is_pdl);
use Test::Exception;
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr wzarr);
use PDL::IO::Zarr::Codec;
use File::Temp qw(tempdir);
use JSON::PP;

my $tmp = tempdir(CLEANUP => 1);
sub same { is_pdl($_[0], $_[1], { atol => 0, rtol => 0, test_name => $_[2] }) }
my $have_zstd = PDL::IO::Zarr::Codec::have_zstd();
my $n = 0;

sub jread { decode_json(do { local (@ARGV, $/) = "$_[0]/zarr.json"; <> }) }

# 型ごとの値(端の値・NaN・inf を含む)。dims (5, 7) = Zarr の shape (7, 5)
sub sample {
    my ($t) = @_;
    my $k = sequence(double, 5, 7);
    my $x;
    if ($t eq 'cfloat' || $t eq 'cdouble') {
        $x = PDL::czip(($k - 17) * 0.25, $k * 0.5 - 3)->convert(PDL::Type->new($t)->enum);
    } elsif ($t eq 'float' || $t eq 'double') {
        $x = (($k - 17) * 0.37)->convert(PDL::Type->new($t)->enum);
        $x->slice('1,0') .= pdl('nan');
        $x->slice('2,0') .= pdl('inf');
        $x->slice('3,0') .= -pdl('inf');
    } else {
        my $ty = PDL::Type->new($t);
        $x = ($k * 37 - 300)->convert($ty->enum);
        # 型の最小・最大(64 ビットは double を通すと丸まるので、整数の演算で作る)
        my $umax = zeroes(ulonglong, 1) - 1;
        my %mm = (sbyte => [-128, 127], byte => [0, 255], short => [-32768, 32767], ushort => [0, 65535],
                  long => [-2147483648, 2147483647], ulong => [0, 4294967295],
                  longlong => [($umax >> 1)->longlong * -1 - 1, ($umax >> 1)->longlong], ulonglong => [0, $umax]);
        $x->slice('0,0') .= $mm{$t}[0];
        $x->slice('4,6') .= $mm{$t}[1];
    }
    return $x;
}

for my $t (qw(sbyte byte short ushort long ulong longlong ulonglong float double cfloat cdouble)) {
    my $x = sample($t);
    for my $cfg ([compressor => 'none'], [compressor => 'gzip'], [compressor => 'gzip', crc32c => 1],
                 [compressor => 'none', endian => 'big'], [compressor => 'none', transpose => [1, 0]],
                 [compressor => 'zstd', endian => 'big', transpose => [1, 0], crc32c => 1]) {
        my %o = @$cfg;
      SKIP: {
            skip 'Compress::Stream::Zstd is not installed', 1 if $o{compressor} eq 'zstd' && !$have_zstd;
            my $p = "$tmp/a" . $n++ . '.zarr';
            wzarr($x, $p, chunks => [2, 3], %o);
            same(rzarr($p), $x, "$t: " . join(' ', map { ref $_ ? "[@$_]" : $_ } @$cfg));
        }
    }
}

# zarr.json は Zarr の向き(PDL の逆順)で書かれる
{
    my $p = "$tmp/eeg.zarr";
    my $x = short(sequence(3, 1001) % 2000 - 1000);
    wzarr($x, $p, chunks => [3, 250], compressor => 'gzip', dimension_names => ['channel', 'time'],
          attributes => { sampling_rate_hz => 500 });
    my $j = jread($p);
    is_deeply($j->{shape}, [1001, 3], 'zarr.json shape is reversed');
    is_deeply($j->{chunk_grid}{configuration}{chunk_shape}, [250, 3], 'chunk_shape is reversed');
    is_deeply($j->{dimension_names}, ['time', 'channel'], 'dimension_names reversed');
    is($j->{data_type}, 'int16', 'data_type');
    is($j->{codecs}[0]{configuration}{endian}, 'little', 'bytes codec little-endian');
    ok(-f "$p/c/4/0" && !-e "$p/c/5", 'chunk files c/<time>/<ch>; last chunk index 4');
    is(-s "$p/c/0/0" > 0, 1, 'chunk written');
    same(rzarr($p, ':,995:1000'), $x->slice(':,995:1000')->sever, 'window from written array');
    is_deeply([PDL::IO::Zarr->open($p)->dimension_names], ['channel', 'time'], 'names read back');
    throws_ok { wzarr($x, $p) } qr/overwrite/, 'refuses to overwrite without overwrite => 1';
    wzarr($x * 2, $p, chunks => [3, 500], compressor => 'none', overwrite => 1);
    ok(!-e "$p/c/3", 'old chunks removed on overwrite');
    same(rzarr($p), $x * 2, 'overwritten array');
    # 引数の誤りで書けないときは、overwrite => 1 でも前の配列が残る
    for my $bad ([attributes => { f => sub { 1 } }], [fill_value => 1.5], [codecs => [{ name => 'nosuch' }]]) {
        dies_ok { wzarr($x, $p, compressor => 'none', overwrite => 1, @$bad) } "bad $bad->[0] dies";
        same(rzarr($p), $x * 2, "bad $bad->[0]: the old array is still there");
    }
}

# 既定のチャンク: 最後の次元だけ切る
{
    my $p = "$tmp/default.zarr";
    my $x = short(sequence(32, 20000));
    wzarr($x, $p, compressor => 'gzip');
    my $z = PDL::IO::Zarr->open($p);
    my @c = $z->chunk_dims;
    is($c[0], 32, 'default chunk keeps all channels');
    ok($c[1] > 1 && $c[1] < 20000, "default chunk cuts the time axis ($c[1])");
    same(rzarr($p), $x, 'default chunks round trip');
}

# fill_value と skip_fill_chunks
{
    my $p = "$tmp/fill.zarr";
    my $x = zeroes(float, 6, 6) + pdl('nan');
    $x->slice('0:1,0:1') .= 3;
    wzarr($x, $p, chunks => [2, 2], fill_value => 'NaN' + 0, skip_fill_chunks => 1, compressor => 'none');
    my @files = glob("$p/c/*/*");
    is(scalar(@files), 1, 'only the non-fill chunk is written');
    is(jread($p)->{fill_value}, 'NaN', 'NaN fill_value as "NaN"');
    same(rzarr($p), $x, 'NaN fill round trip');

    my $pc = "$tmp/fillc.zarr";
    my $xc = PDL::czip(sequence(3, 5), -sequence(3, 5));
    wzarr($xc, $pc, chunks => [2, 2], fill_value => [1.5, -2], compressor => 'none');
    is_deeply(jread($pc)->{fill_value}, [1.5, -2], 'complex fill_value [re, im]');
    same(rzarr($pc), $xc, 'complex with edge chunks padded by fill');

    my $pu = "$tmp/fillu64.zarr";
    my $xu = zeroes(ulonglong, 3) + 5;
    wzarr($xu, $pu, chunks => [2], fill_value => '18446744073709551615', compressor => 'none');
    my $u = PDL::IO::Zarr->open($pu)->_filled('ulonglong', 2);
    is("" . $u->slice('(0)'), '18446744073709551615', 'uint64 fill_value kept exactly');
}

# 否定対照: crc32c の破損は検出される
{
    my $p = "$tmp/crc.zarr";
    wzarr(short(sequence(4, 4)), $p, chunks => [4, 4], compressor => 'none', crc32c => 1);
    my $f = "$p/c/0/0";
    open my $fh, '+<:raw', $f or die $!;
    seek $fh, 3, 0; print {$fh} "\xFF"; close $fh;
    throws_ok { rzarr($p) } qr/crc32c mismatch/, 'corrupted chunk is detected by crc32c';

    # gzip だけでも、本体・末尾の CRC の破損と、途中で切れたチャンクは検出される
    my $q = "$tmp/gz_bad.zarr";
    wzarr(short(sequence(4, 400) % 97), $q, chunks => [4, 400], compressor => 'gzip');
    my $g = "$q/c/0/0";
    my $raw = do { local $/; open my $gh, '<:raw', $g or die; <$gh> };
    for my $case (['body', sub { substr($_[0], 20, 1) ^= "\xFF" }], ['trailer crc', sub { substr($_[0], -8, 1) ^= "\x01" }],
                  ['truncated', sub { substr($_[0], -10) = '' }]) {
        my $bad = $raw;
        $case->[1]->($bad);
        open my $gh, '>:raw', $g or die; print {$gh} $bad; close $gh;
        throws_ok { rzarr($q) } qr/gzip/, "corrupted gzip chunk is detected ($case->[0])";
    }
}

# シャード: 全型 × いくつかのコーデック、端の欠けたシャード(配列の外の内側のチャンクは空)
for my $t (qw(sbyte short ulonglong double cfloat cdouble)) {
    my $x = sample($t);
    for my $cfg ([compressor => 'none'], [compressor => 'gzip', crc32c => 1],
                 [compressor => 'none', endian => 'big', transpose => [1, 0], index_location => 'start'],
                 [compressor => 'gzip', index_crc32c => 0],
                 [compressor => 'zstd', checksum => 1]) {
        my %o = @$cfg;
      SKIP: {
            skip 'Compress::Stream::Zstd is not installed', 1 if $o{compressor} eq 'zstd' && !$have_zstd;
            my $p = "$tmp/s" . $n++ . '.zarr';
            wzarr($x, $p, chunks => [2, 3], shards => [4, 3], %o);
            same(rzarr($p), $x, "$t sharded: " . join(' ', map { ref $_ ? "[@$_]" : $_ } @$cfg));
        }
    }
}

# シャードの zarr.json とファイル
{
    my $p = "$tmp/shard.zarr";
    my $x = short(sequence(3, 1001) % 2000 - 1000);
    wzarr($x, $p, chunks => [3, 100], shards => [3, 400], compressor => 'gzip');
    my $j = jread($p);
    is_deeply($j->{chunk_grid}{configuration}{chunk_shape}, [400, 3], 'shard shape is the chunk grid, reversed');
    my $sc = $j->{codecs}[0];
    is($sc->{name}, 'sharding_indexed', 'only codec: sharding_indexed');
    is(scalar @{ $j->{codecs} }, 1, 'one outer codec');
    is_deeply($sc->{configuration}{chunk_shape}, [100, 3], 'inner chunk shape reversed');
    is_deeply([map { $_->{name} } @{ $sc->{configuration}{index_codecs} }], ['bytes', 'crc32c'], 'index codecs');
    is($sc->{configuration}{index_location}, 'end', 'index at the end by default');
    is_deeply([sort map { s{.*/c/}{}r } glob("$p/c/*/*")], ['0/0', '1/0', '2/0'], 'three shard files');
    # 最後のシャード(800..1000)には内側のチャンクが 3 個(800, 900, 1000)、4 個目は配列の外
    my $f = "$p/c/2/0";
    my $raw = do { local $/; open my $fh, '<:raw', $f or die; <$fh> };
    my @ix = unpack('Q<*', substr($raw, -(16 * 4 + 4), 16 * 4));
    is_deeply([@ix[6, 7]], [('18446744073709551615') x 2], 'inner chunk outside the array is empty in the index');
    is($ix[0], 0, 'first inner chunk at offset 0');
    is($ix[2], $ix[1], 'inner chunks are packed in C order');
    my $z = PDL::IO::Zarr->open($p);
    is_deeply([$z->chunk_dims], [3, 100], 'chunk_dims is the inner chunk');
    is_deeply([$z->shard_dims], [3, 400], 'shard_dims');
    same(rzarr($p, ':,350:850'), $x->slice(':,350:850')->sever, 'window across two shard boundaries');

    my $q = "$tmp/shard_skip.zarr";
    my $y = zeroes(short, 3, 1000);
    $y->slice(':,450:460') .= 7;
    wzarr($y, $q, chunks => [3, 100], shards => [3, 400], compressor => 'none', skip_fill_chunks => 1);
    is_deeply([sort map { s{.*/c/}{}r } glob("$q/c/*/*")], ['1/0'], 'skip_fill_chunks: shards with only fill are not written');
    my $r2 = do { local $/; open my $fh, '<:raw', "$q/c/1/0" or die; <$fh> };
    is(length($r2), 3 * 100 * 2 + 16 * 4 + 4, 'skip_fill_chunks: one inner chunk plus the index');
    same(rzarr($q), $y, 'skip_fill_chunks round trip');
}

# 誤った指定
{
    my $x = short(sequence(4, 10));
    throws_ok { wzarr($x, "$tmp/e1.zarr", chunks => [4, 3], shards => [4, 8]) } qr/multiples of chunks/, 'shards not a multiple of chunks';
    throws_ok { wzarr($x, "$tmp/e2.zarr", chunks => [4, 2], shards => [4]) } qr/shards has 1 entries/, 'shards with the wrong length';
    throws_ok { wzarr($x, "$tmp/e3.zarr", chunks => [4, 2], index_location => 'start') } qr/need shards/, 'index_location without shards';
    throws_ok { wzarr($x, "$tmp/e4.zarr", chunks => [4, 2], shards => [4, 4], index_location => 'middle') } qr/index_location/, 'bad index_location';
}

# 否定対照: シャードのインデックスとシャードの中のチャンクの破損
{
    my $p = "$tmp/shard_crc.zarr";
    wzarr(short(sequence(4, 8)), $p, chunks => [4, 2], shards => [4, 8], compressor => 'none', crc32c => 1);
    my $f = "$p/c/0/0";
    my $size = -s $f;
    my $poke = sub {
        my ($off) = @_;
        open my $fh, '+<:raw', $f or die $!;
        seek $fh, $off, 0; read $fh, my $b, 1;
        seek $fh, $off, 0; print {$fh} chr(ord($b) ^ 0xFF); close $fh;
    };
    $poke->($size - 10);    # インデックスの中
    throws_ok { rzarr($p) } qr/shard index.*crc32c mismatch/, 'corrupted shard index is detected by crc32c';
    $poke->($size - 10);    # 戻す
    same(rzarr($p), short(sequence(4, 8)), 'restored');
    $poke->(3);             # 最初の内側のチャンクの中
    throws_ok { rzarr($p, ':,0:1') } qr/inner chunk 0.*crc32c mismatch/, 'corrupted inner chunk is detected by its crc32c';
    lives_ok { rzarr($p, ':,2:7') } 'other inner chunks of the shard still read';

    # 範囲がファイルの外を指すインデックス(crc32c なしで書いて、offset を書き換える)
    my $q = "$tmp/shard_bad_offset.zarr";
    wzarr(short(sequence(4, 8)), $q, chunks => [4, 2], shards => [4, 8], compressor => 'none', index_crc32c => 0);
    my $g = "$q/c/0/0";
    my $raw = do { local $/; open my $fh, '<:raw', $g or die; <$fh> };
    substr($raw, -64, 8) = pack('Q<', 1_000_000);
    open my $fh, '>:raw', $g or die; print {$fh} $raw; close $fh;
    throws_ok { rzarr($q, ':,0:1') } qr/outside the file/, 'index pointing outside the shard file';
    truncate $g, 20;
    throws_ok { rzarr($q) } qr/less than its index/, 'shard shorter than its index';
}

# 0 次元
{
    my $p = "$tmp/scalar.zarr";
    wzarr(pdl(double, 2.5), $p, compressor => 'none');
    my $s = rzarr($p);
    is($s->ndims, 0, '0-d array');
    is($s->sclr, 2.5, '0-d value');
}

done_testing;
