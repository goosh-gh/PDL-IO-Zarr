# CRC-32C を Perl で計算する経路(Digest::CRC が無いとき)。既知の値、Digest::CRC との一致、
# Digest::CRC を隠したときの crc32c とシャードの書き込み・読み戻し・破損の検出を確かめる。
use strict;
use warnings;
use Test::More;
# 読み込みを止めると _crc32c は Perl の計算に落ちる。照合用の Digest::CRC はその前に読んでおく
my $have;
BEGIN {
    $have = eval { require Digest::CRC; 1 };
    delete $INC{'Digest/CRC.pm'};
    unshift @INC, sub { die "hidden for this test\n" if $_[1] eq 'Digest/CRC.pm'; return };
}
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr wzarr);
use PDL::IO::Zarr::Codec;
use File::Temp qw(tempdir);

my $tmp = tempdir(CLEANUP => 1);

# RFC 3720 B.4 と、多項式の目録にある "123456789" の値
my @known = (
    ['123456789',                     0xE3069283],
    ["\0" x 32,                       0x8A9136AA],
    ["\xFF" x 32,                     0x62A8AB43],
    [join('', map chr, 0 .. 31),      0x46DD794E],
    [join('', map chr, reverse 0 .. 31), 0x113FDB5C],
    ['',                              0],
);
is(PDL::IO::Zarr::Codec::_crc32c_perl($_->[0]), $_->[1], sprintf 'known value %08x', $_->[1]) for @known;

SKIP: {
    skip 'Digest::CRC is not installed', 1 if !$have;
    my $s = join '', map { chr(($_ * 167 + ($_ >> 7)) & 255) } 0 .. 140000;
    my @bad;
    for my $n (1 .. 9, 65533 .. 65541, 131072, 140001) {
        my $d = Digest::CRC->new(width => 32, init => 0xffffffff, xorout => 0xffffffff,
                                 refin => 1, refout => 1, poly => 0x1EDC6F41, cont => 0);
        $d->add(substr $s, 0, $n);
        push @bad, $n if $d->digest != PDL::IO::Zarr::Codec::_crc32c_perl(substr $s, 0, $n);
    }
    is("@bad", '', 'same values as Digest::CRC, also at the block boundary');
}

my $x = sequence(short, 6, 8);
for my $case (['chunks', chunks => [3, 4], crc32c => 1], ['shards', chunks => [3, 2], shards => [6, 4]]) {
    my ($name, @opt) = @$case;
    my $p = "$tmp/$name.zarr";
    wzarr($x, $p, compressor => 'none', @opt);
    ok(all(rzarr($p) == $x), "$name: written and read without Digest::CRC");
    ok(!$INC{'Digest/CRC.pm'}, "$name: Digest::CRC was not loaded");
    my $f = "$p/c/0/0";
    open my $fh, '+<:raw', $f or die "$f: $!";
    seek $fh, $name eq 'chunks' ? 2 : -8, $name eq 'chunks' ? 0 : 2;
    read $fh, my $b, 1;
    seek $fh, -1, 1;
    print $fh chr(ord($b) ^ 255);
    close $fh or die "$f: $!";
    ok(!eval { rzarr($p); 1 } && $@ =~ /crc32c mismatch/, "$name: corruption is detected");
}

done_testing();
