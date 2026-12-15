#  README – MinimalDNS

> **⚠️ Not for public consumption.** This package is published only so it can be
> pulled in ato some other private packages. It is **not ready
> for any sort of use**, has no stability guarantees, and will change or break
> without warning. Nobody should waste time looking at it or depending on it. If
> you need a DNS client, use something else.

MinimalDNS is a Swift Concurrency friendly DNS client built on top of Unix sockets for simplicity.
It basically does what I need and not anything more.

- Make a MinimalDNS actor which talks to a set of DNS servers. We expect these to either be
  recursive or authoritative for the question we ask. We do not do resolution.
- UDP only. This is catastrophic if you think you are going to use 1.1.1.1 from CloudFlare, they
  have spurious TC error codes which you aren't noticing because your existing client falls back
  to TCP.
- Supports retry and timeout.
- Supports Unicode names, it does the IDNA 2008/Unicode #46 translation to the A-Label format.

Example:
````
  let dnsServer = try await MinimalDNS(servers: ["8.8.8.8"], logger: myLogger)
  async let result = try await dnsServer.lookupIPv4(name: "My.høst.eu")
  async let result2 = try await dnsServer.lookupIPv4(name: "your.høst.eu")
  ...
  print( "Our hosts are \(try await result) and \(try await result2)")
````
## TODO

- add a TCP fallback, but that gets a lot more state than I like.
- Turn down that logging! It's crazy now.
- The Unicode processing doesn't detect a lot of errors, this is a little
  bit of a problem if they hit a wildcard domain, they will show as hits.
  Work through that eventually. The IdnaTests cover those cases, but I ignore
  them now and only check against the non-error encodings. See: [Unicode #46](https://unicode.org/reports/tr46/#Testing_Conformance)
- An API where we swear with are a-lable,u-label, or regular old ascii? Then we 
  can skip the idna2008 unicode mapping?

## License

MIT. See [LICENSE](LICENSE).

