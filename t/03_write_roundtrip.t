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
