# Every public function must be in pdldoc, with a description.
#
# pdldoc lists a =head2 under =head1 FUNCTIONS, METHODS, CONSTRUCTORS or OPERATORS, and
# shows the paragraph after its "=for ref" line.  Public means: a sub at the start of a
# line, or an exported name, that begins with a lower-case letter.
#
# The idea is from t/pdldoc.t in C.J. Collier's PDL::ML distributions.
use strict;
use warnings;
use Test::More;
use File::Find qw(find);

BEGIN { eval { require PDL::Doc; 1 } or plan skip_all => 'needs PDL::Doc' }

# Modules that are not for users: their functions need no description.
my %internal = map +($_ => 1), qw(
  PDL::IO::Zarr::Codec PDL::IO::Zarr::Meta PDL::IO::Zarr::Store
);

# A .pd becomes a .pm only in blib, by make.
my ($dir, @pd) = ('lib');
find({ no_chdir => 1, wanted => sub { push @pd, $_ if /\.pd\z/ && !m{(?:^|/)(?:blib|t)/} } }, '.');
if (@pd) {
  $dir = 'blib/lib';
  plan skip_all => 'run make first' if !-d $dir;
}
my @files;
find({ no_chdir => 1, wanted => sub { push @files, $_ if /\.pm\z/ && !m{/Demos/} } }, $dir);

for my $file (sort @files) {
  open my $fh, '<', $file or die "$file: $!";
  my $code = do { local $/; <$fh> };
  close $fh;
  $code =~ s/^=[a-zA-Z].*?(?:^=cut\b[^\n]*\n|\z)//gms;
  $code =~ s/^__(?:END|DATA)__\n.*//ms;
  my ($module) = $code =~ /^\s*package\s+([\w:]+)/m;
  next if !defined $module or $internal{$module};
  my %public = map +($_ => 1), $code =~ /^sub\s+([a-z]\w*)/gm;
  $public{$_} = 1 for grep /^[a-z]\w*\z/,
    map split(' ', $_), $code =~ /\@EXPORT(?:_OK)?\s*=\s*qw\s*[(\[{\/]([^)\]}\/]*)/g;
  delete @public{qw(import unimport)};
  my $doc = PDL::Doc->new;
  $doc->scan($file);
  my $found = $doc->gethash || {};
  my $described = sub {
    my $entry = ($found->{ $_[0] } || {})->{$module} or return 0;
    $entry = ($found->{ $entry->{Crossref} } || {})->{$module} || {} if defined $entry->{Crossref};
    ($entry->{Ref} // '') =~ /\S/;
  };
  is join(' ', grep !$described->($_), sort keys %public), '', "$module: every public function has a description";
  # "=head2 f($x, $y)" makes a function name of "$y)" in PDL 2.106 and before
  is join(' ', grep !/^[\w:]+\z/, sort keys %$found), '', "$module: only function names in =head2";
}
done_testing;
