# zarr.json の文字: 非 ASCII の attributes と dimension_names('µV'、日本語)が、文字列(use utf8)で渡しても
# UTF-8 のバイト列(use utf8 なし)で渡しても同じ文字で読み戻り、Python の zarr でも同じ文字になる。
use strict;
use warnings;
use utf8;
use Test::More;
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr wzarr);
use File::Temp qw(tempdir);
use Encode ();
use JSON::PP;

my $tmp = tempdir(CLEANUP => 1);
my $x = sequence(float, 3, 4);
my %text = (units => 'µV', name => '電位', mixed => 'µ電', 'キー' => 'é');
my @names = ('チャンネル', 'time');
my @warn;
local $SIG{__WARN__} = sub { push @warn, @_ };

sub slurp { open my $fh, '<:raw', "$_[0]/zarr.json" or die $!; local $/; <$fh> }
sub spew  { open my $fh, '>:raw', "$_[0]/zarr.json" or die $!; print {$fh} $_[1]; close $fh }

wzarr($x, "$tmp/chars.zarr", compressor => 'none', attributes => { %text, n => 500, s => '0012' },
      dimension_names => \@names);
my %bytes = map { Encode::encode('UTF-8', $_) } %text;
wzarr($x, "$tmp/bytes.zarr", compressor => 'none', attributes => { %bytes, n => 500, s => '0012' },
      dimension_names => [map { Encode::encode('UTF-8', $_) } @names]);

for my $f (qw(chars bytes)) {
    my $text = slurp("$tmp/$f.zarr");
    ok($text !~ /[^\x00-\x7f]/, "$f: zarr.json is ASCII");
    my $z = PDL::IO::Zarr->open("$tmp/$f.zarr");
    is_deeply($z->attributes, { %text, n => 500, s => '0012' }, "$f: attributes read back");
    is_deeply([$z->dimension_names], \@names, "$f: dimension_names read back");
    like($text, qr/"n" : 500\b/, "$f: a number stays a number");
    like($text, qr/"s" : "0012"/, "$f: a string stays a string");
}

# 非 ASCII をそのまま UTF-8 で書いた zarr.json(ほかのプログラムが書いたもの)
my $j = decode_json(slurp("$tmp/chars.zarr"));
spew("$tmp/chars.zarr", encode_json($j));
like(slurp("$tmp/chars.zarr"), qr/[^\x00-\x7f]/, 'zarr.json now holds raw UTF-8');
is_deeply(PDL::IO::Zarr->open("$tmp/chars.zarr")->attributes, { %text, n => 500, s => '0012' }, 'raw UTF-8 is read');

# 0.03 が書いた、'µ' が 1 バイト(UTF-8 として正しくない)のファイル
(my $old = slurp("$tmp/bytes.zarr")) =~ s/"units" : "[^"]*"/"units" : "\xB5V"/ or die;
spew("$tmp/bytes.zarr", $old);
is(PDL::IO::Zarr->open("$tmp/bytes.zarr")->attributes->{units}, 'µV', 'a one-byte 0xB5 written by 0.03 is read');

is_deeply(\@warn, [], 'no warnings');
done_testing;
