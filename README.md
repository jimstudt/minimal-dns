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
- On a cache miss, `MinimalDNS.lookup` queries the first configured server over UDP,
  advertising 4096 bytes with EDNS(0). After 750 ms without a reply it retries
  with 1232 bytes for 1.5 seconds. A second timeout or a matching truncated
  reply on either attempt triggers one TCP query to the same address and port.
- Each TCP query owns one nonblocking socket with a shared two-second deadline
  for connect, write and read. It closes on completion, cancellation or error.
  Each resolver allows up to 16 concurrent TCP queries. Excess attempts fail
  immediately with `.serverFailure`. A truncated TCP reply throws `.truncated`.
- The lower-level `Resolver.resolve` still makes a single UDP attempt (1232 bytes).
- Supports Unicode names, it does the IDNA 2008/Unicode #46 translation to the A-Label format.

Example:
````
  let dnsServer = try await MinimalDNS(servers: ["1.1.1.1"], logger: myLogger)
  async let result = try await dnsServer.lookupIPv4(name: "My.høst.eu")
  async let result2 = try await dnsServer.lookupIPv4(name: "your.høst.eu")
  ...
  print( "Our hosts are \(try await result) and \(try await result2)")
````
## TODO

- Turn down that logging! It's crazy now.
- The Unicode processing doesn't detect a lot of errors, this is a little
  bit of a problem if they hit a wildcard domain, they will show as hits.
  Work through that eventually. The IdnaTests cover those cases, but I ignore
  them now and only check against the non-error encodings. See: [Unicode #46](https://unicode.org/reports/tr46/#Testing_Conformance)
- An API where we swear with are a-lable,u-label, or regular old ascii? Then we 
  can skip the idna2008 unicode mapping?

## License

MIT. See [LICENSE](LICENSE).

