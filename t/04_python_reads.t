# PDL::IO::Zarr が書いた配列を Python の zarr(正解)で読めるかを確かめる。
# Python の zarr 3.x が無ければ飛ばす。Python は環境変数 ZARR_PYTHON で指定できる(既定は python3)。
#   ZARR_PYTHON=~/venv/zarr/bin/python prove -l t/04_python_reads.t
use strict;
use warnings;
use utf8;
use Test::More;
use PDL::LiteF;
use PDL::IO::Zarr qw(wzarr);
use PDL::IO::Zarr::Codec;
use File::Temp qw(tempdir);
use JSON::PP;
use FindBin;

my $py = $ENV{ZARR_PYTHON} || 'python3';
my $v = `$py -I -c "import zarr, numpy; print(zarr.__version__)" 2>/dev/null`;
chomp $v if defined $v;
plan skip_all => "Python zarr 3.x not found ($py; set ZARR_PYTHON)" unless $v && $v =~ /^3\./;
my $need_crc = !system("$py -I -c 'import crc32c' 2>/dev/null") ? 0 : 1;

my $d = tempdir(CLEANUP => 1);
my $have_zstd = PDL::IO::Zarr::Codec::have_zstd();
my %DT = (sbyte => 'int8', byte => 'uint8', short => 'int16', ushort => 'uint16', long => 'int32',
          ulong => 'uint32', longlong => 'int64', ulonglong => 'uint64', float => 'float32',
          double => 'float64', cfloat => 'complex64', cdouble => 'complex128');
my @man;

sub add {
    my ($name, $x, %o) = @_;
    my $extra = delete $o{_extra} // {};
    wzarr($x, "$d/$name.zarr", %o);
    open my $fh, '>:raw', "$d/$name.raw" or die $!;
    print {$fh} ${ $x->copy->get_dataref };
    close $fh;
    push @man, { name => $name, dtype => $DT{ "" . $x->type }, c_shape => [reverse $x->dims], %$extra };
}

my $k = sequence(double, 5, 7);
for my $t (sort keys %DT) {
    my $ty = PDL::Type->new($t);
    my $x = $t =~ /^c/ ? PDL::czip($k - 17, $k * 0.5)->convert($ty->enum) : ($k * 37 - 300)->convert($ty->enum);
    $x->slice('1,0') .= pdl('nan') if $t eq 'float' || $t eq 'double';
    add("t_$t", $x, chunks => [2, 3], compressor => 'none');
}
my $s = short(sequence(4, 1003) % 4000 - 2000);
add('gzip', $s, chunks => [4, 250], compressor => 'gzip', level => 1);
add('big_transpose', $s, chunks => [3, 250], compressor => 'gzip', endian => 'big', transpose => [1, 0]);
add('nd3_transpose', long(sequence(6, 5, 4)), chunks => [4, 2, 3], compressor => 'none', transpose => [2, 0, 1]);
add('eeg', $s, chunks => [4, 250], compressor => 'gzip', dimension_names => ['channel', 'time'],
    attributes => { sampling_rate_hz => 500 }, _extra => { window => [240, 760], dimension_names => ['time', 'channel'] });
{
    my %at = (units => 'µV', name => '電位', sampling_rate_hz => 500);    # zarr.json の文字コード
    add('text', $s, compressor => 'none', attributes => \%at, dimension_names => ['チャンネル', 'time'],
        _extra => { attributes => \%at, dimension_names => ['time', 'チャンネル'] });
}
{
    my $h = $s->copy;    # ndarray のヘッダが、Python からは普通の attributes に見える
    $h->sethdr({ NAXIS => 2, CDELT2 => 0.002, CUNIT2 => 's', BUNIT => 'uV', zarr => { x => 1 } });
    add('hdr', $h, compressor => 'none', attributes => { BUNIT => 'mV', site => ['a', 1] },
        _extra => { attributes => { NAXIS => 2, CDELT2 => 0.002, CUNIT2 => 's', BUNIT => 'mV', site => ['a', 1] } });
}
add('fill_skip', zeroes(float, 4, 9) + 1.25, chunks => [2, 2], fill_value => 1.25, skip_fill_chunks => 1, compressor => 'none');
add('crc32c', $s, chunks => [4, 250], compressor => 'gzip', crc32c => 1) unless $need_crc;
# シャード(既定のインデックスは bytes + crc32c なので、Python 側に crc32c が要る)
unless ($need_crc) {
    add('shard', $s, chunks => [4, 100], shards => [4, 400], compressor => 'gzip',
        _extra => { window => [350, 850] });
    add('shard_start_big_transpose', $s, chunks => [2, 100], shards => [4, 300], compressor => 'none',
        endian => 'big', transpose => [1, 0], index_location => 'start');
    add('shard_nd3', long(sequence(6, 5, 4)), chunks => [3, 1, 2], shards => [6, 3, 4], compressor => 'gzip');
    add('shard_skip', do { my $y = zeroes(float, 4, 900) - 1; $y->slice(':,410:420') .= 3; $y },
        chunks => [4, 100], shards => [4, 400], fill_value => -1, skip_fill_chunks => 1, compressor => 'none');
}
add('shard_no_index_crc', $s, chunks => [4, 100], shards => [4, 400], compressor => 'gzip', index_crc32c => 0);
if ($have_zstd) {
    add('zstd', $s, chunks => [4, 250], compressor => 'zstd');
    add('zstd_checksum', $s, chunks => [4, 250], compressor => 'zstd', level => 3, checksum => 1);
    add('zstd_big_c128', PDL::czip($k, -$k), chunks => [2, 3], compressor => 'zstd', endian => 'big');
}
open my $mf, '>', "$d/manifest.json" or die $!;
print {$mf} encode_json(\@man);
close $mf;

my @out = `$py -I "$FindBin::Bin/zarr_python_check.py" "$d" 2>&1`;
chomp @out;
my %res = map { /^(not ok|ok) (\S+)\s*(.*)$/ ? ($2 => [$1, $3]) : () } @out;
for my $c (@man) {
    my $r = $res{ $c->{name} };
    ok($r && $r->[0] eq 'ok', "python zarr $v reads $c->{name}") or diag($r ? $r->[1] : join("\n", @out));
}
note('crc32c and shard cases skipped: Python package crc32c is missing') if $need_crc;
note('zstd cases skipped: Compress::Stream::Zstd is missing') unless $have_zstd;
done_testing;
