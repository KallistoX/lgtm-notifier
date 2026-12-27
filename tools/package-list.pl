# What `cargo tree` says in, a list of the packages in CycloneDX out, see the Containerfile. Without it a scan for known holes sees nothing in a static program.
#
# Also has what is only needed to build it, because one of those brings OpenSSL along.
use strict;
my %packages;
while (<STDIN>) {
    m{^(\S+) v(\S+)} or die "Not a package: $_";
    # Our own one.
    next if m{ \(/};
    my ($name, $version) = ($1, $2);
    (my $encoded = $version) =~ s/\+/%2B/g;
    $packages{"$name $version"} = qq({"type":"library","bom-ref":"$name\@$version","name":"$name","version":"$version","purl":"pkg:cargo/$name\@$encoded"});
}
die "OpenSSL is missing\n" unless grep { /^openssl-src / } keys %packages;
print qq({"bomFormat":"CycloneDX","specVersion":"1.6","version":1,"components":[), join(",", map { $packages{$_} } sort keys %packages), "]}\n";
