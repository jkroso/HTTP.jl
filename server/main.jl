@use Reseau: TCP
@use "github.com/jkroso/URI.jl" URI
@use "../status" messages

struct HTTPServer <: Base.IOServer
  tcp::TCP.Listener
  task::Task
end

Base.close(s::HTTPServer) = close(s.tcp)
Base.wait(s::HTTPServer) = wait(s.task)

"""
Listen for HTTP requests on `port`. Returns a HTTPServer which
should be `wait`ed on to hold the process open and ensure any
async errors are displayed

```julia
server = serve(3000) do req::Request{:GET}
  Response("Hello world")
end

println("server listening on http://localhost:3000")
wait(server)
```
"""
serve(fn::Any, port::Integer, addr::AbstractString="127.0.0.1") = serve(fn, TCP.listen("tcp", "$addr:$port"))
serve(fn::Any, server::TCP.Listener) = HTTPServer(server, @async handle_requests(fn, server))

handle_requests(fn::Any, server::TCP.Listener) =
  while isopen(server)
    sock = TCP.accept(server)
    @async begin
      keepalive = true
      while keepalive && request_received(sock)
        try
          request = Request(sock)
          keepalive = get(request.meta, "Connection", "keep-alive") == "keep-alive"
          response = fn(request)
          # The next request starts where this one's body ends. Throw away
          # what the handler didn't read, or close the connection after
          # this response when that would cost too much.
          if !settle!(request)
            keepalive = false
            response isa Response && response.meta isa AbstractDict && (response.meta["Connection"] = "close")
          end
          write(sock, response)
        catch e
          if !isEPIPE(e)
            isopen(sock) && write(sock, Response(500))
            Base.showerror(stderr, e)
            Base.show_backtrace(stderr, catch_backtrace())
            break
          end
        end
      end
      close(sock)
    end
  end

# Block until the next request's first byte arrives (keep-alive) or the peer
# closes. Reseau signals a reset by throwing rather than reporting EOF.
request_received(io::TCP.Conn) = try
  !eof(io)
catch e
  isECONNRESET(e) || rethrow(e)
  false
end

# EPIPE just means we tried to write to a closed stream
isEPIPE(e::Base.IOError) = e.code == -Libc.EPIPE
isEPIPE(e::Base.SystemError) = e.errnum == Libc.EPIPE
isEPIPE(e::Any) = false
# ECONNRESET just means the client closed the stream
isECONNRESET(e::Any) = false
isECONNRESET(e::Base.IOError) = e.code == -Libc.ECONNRESET
isECONNRESET(e::Base.SystemError) = e.errnum == Libc.ECONNRESET

"""
serve without the task wrapper so that stack traces can be preserved
"""
debug(fn::Any, port::Integer) = debug(fn, TCP.listen("tcp", "127.0.0.1:$port"))
debug(fn::Any, server::TCP.Listener) = handle_requests(fn, server)

const Headers = Dict{String, String}

struct Request{method}
  uri::URI
  meta::Headers
  data::IO
end

Base.show(io::IO, r::Request) = begin
  print(io, typeof(r), '(', '"', r.uri, '"',  ',')
  repr(io, r.meta)
  print(io, ',')
  repr(io, r.data)
  print(io, ')')
end

"""
The body of a request, read off the connection as the handler asks for it.
It ends where the request's body ends, so a handler that reads to its end
never reads the next request on a kept-alive connection. A chunked body comes
out with its chunks joined, as the bytes that the client meant to send.

`left` is the number of bytes of the body (or of its current chunk) still on
the connection. `chunked` bodies read the size of each chunk as they get to
it, and `done` says that the last one has been read.
"""
mutable struct Body <: IO
  io::IO
  left::Int
  chunked::Bool
  done::Bool
  started::Bool   # a chunk has been read, so a CRLF ends it before the next chunk's size
end

Body(io::IO, length::Integer) = Body(io, length, false, length == 0, false)
chunked_body(io::IO) = Body(io, 0, true, false, false)

"The body of the request with headers `meta`, on `io`. A request with neither header has no body."
Body(io::IO, meta::AbstractDict) = begin
  te = cl = ""
  for (k, v) in meta
    key = lowercase(k)
    key == "transfer-encoding" && (te = lowercase(v))
    key == "content-length" && (cl = strip(v))
  end
  occursin("chunked", te) && return chunked_body(io)
  n = isempty(cl) ? 0 : parse(Int, cl)
  n >= 0 || error("negative Content-Length: $n")
  Body(io, n)
end

"Read the size line of the next chunk. The last chunk (size 0) is followed by trailers, which are skipped."
next_chunk!(b::Body) = begin
  b.started && (readline(b.io); nothing)   # the CRLF after the previous chunk's bytes
  line = readline(b.io)
  isempty(line) && eof(b.io) && throw(EOFError())
  b.started = true
  b.left = parse(Int, strip(first(split(line, ';'))), base=16)
  if b.left == 0
    while !isempty(readline(b.io)) end   # trailers, up to the empty line
    b.done = true
  end
  b
end

Base.eof(b::Body) = begin
  b.left > 0 && return false
  b.done && return true
  next_chunk!(b)
  b.done
end


Base.read(b::Body, ::Type{UInt8}) = begin
  eof(b) && throw(EOFError())
  x = read(b.io, UInt8)
  b.left -= 1
  b.chunked || b.left > 0 || (b.done = true)
  x
end

"At most `n` bytes from `io`: those that have come, after waiting for one. None at its end."
arrived(io::TCP.Conn, n::Integer) = begin
  buf = Vector{UInt8}(undef, n)
  k = try readbytes!(io, buf, n; all=false) catch e; e isa EOFError ? 0 : rethrow() end
  resize!(buf, k)
end
arrived(io::IO, n::Integer) = eof(io) ? UInt8[] : read(io, clamp(bytesavailable(io), 1, n))

"Up to `n` bytes of the body: those that have come, after waiting for one. None at its end."
take(b::Body, n::Integer) = begin
  eof(b) && return UInt8[]
  bytes = arrived(b.io, min(n, b.left))
  isempty(bytes) && throw(EOFError())
  b.left -= length(bytes)
  b.chunked || b.left > 0 || (b.done = true)
  bytes
end

Base.readavailable(b::Body) = take(b, typemax(Int))

Base.readbytes!(b::Body, out::Vector{UInt8}, nb::Integer=length(out)) = begin
  n = 0
  while n < nb && !eof(b)
    bytes = take(b, nb - n)
    length(out) < n + length(bytes) && resize!(out, n + length(bytes))
    copyto!(out, n + 1, bytes, 1, length(bytes))
    n += length(bytes)
  end
  n
end

Base.unsafe_read(b::Body, p::Ptr{UInt8}, n::UInt) = begin
  while n > 0
    bytes = take(b, n)
    isempty(bytes) && throw(EOFError())
    GC.@preserve bytes unsafe_copyto!(p, pointer(bytes), length(bytes))
    p += length(bytes)
    n -= length(bytes)
  end
  nothing
end

Base.read(b::Body) = begin
  out = UInt8[]
  while !eof(b)
    append!(out, take(b, typemax(Int)))
  end
  out
end

"The most bytes of a body that the server reads and throws away to keep a connection open. Go's server keeps the same limit."
const DRAIN_LIMIT = 256 * 1024

"""
Throw away the rest of the request's body, so that the connection is ready
for the next request. It's false when the server should close the connection
instead: the body had more than `limit` bytes left, or the client asked to
send it only once the server agreed (`Expect: 100-continue`), so it may never
come.
"""
settle!(req) = begin
  b = req.data
  (b isa Body && !b.done) || return true
  any(((k, v),) -> lowercase(k) == "expect", req.meta) && return false
  b.chunked || b.left <= DRAIN_LIMIT || return false
  thrown = 0
  while !eof(b)
    thrown += length(take(b, DRAIN_LIMIT + 1 - thrown))
    thrown > DRAIN_LIMIT && return false
  end
  true
end

"""
parse an incoming HTTP stream into a Request object

```julia
Request("GET /")
```
"""
Request(http::AbstractString) = Request(IOBuffer(http))
Request(io::IO) = begin
  head = readuntil(io, "\r\n")
  parts = split(head, ' ')
  @assert length(parts) >= 2 "malformed HTTP head: $(repr(head))"
  verb, path = parts
  meta = Headers()
  for line in eachline(io)
    isempty(line) && break
    key, value = split(line, ": ")
    meta[key] = value
  end
  Request{Symbol(verb)}(URI(path), meta, Body(io, meta))
end

verb(::Request{method}) where method = String(method)

struct Response{T}
  status::Integer
  meta::Dict
  data::T
end

Base.show(io::IO, r::Response) = begin
  print(io, "Response(", Int(r.status), ",")
  showcompact(io, r.meta)
  print(io, ",")
  showcompact(io, r.data)
  print(io, ')')
end

Response(data::Any) = Response(200, data)
Response(s::Integer=200) = Response(s, Headers(), "")
Response(s::Integer, m::Dict) = Response(s, m, "")
Response(m::Dict, data::Any) = Response(200, m, data)
Response(s::Integer, data::Any) = Response(s, Headers(), data)
Response(typ::AbstractString, data::Any) = Response(MIME(typ), data)
Response(mime::MIME, data::Any) = Response(200, mime, data)
Response(s::Integer, typ::AbstractString, data::Any) = Response(s, MIME(typ), data)
Response(s::Integer, mime::MIME, data::Any) = begin
  body = applicable(show, stdout, mime, data) ? sprint(show, mime, data) : data
  Response(s, Dict("Content-Type"=>string(mime)), body)
end

const PROTOCOL = b"HTTP/1.1 "
const CLRF = b"\r\n"

"""
Render a Response as an outgoing HTTP message
"""
Base.write(io::IO, r::Response{T}) where T = begin
  b = write(io, PROTOCOL, string(r.status), ' ', messages[r.status])
  for (key, value) in r.meta
    if key == "Set-Cookie"
      for cookie in vcat(value)
        b += write(io, CLRF, key, b": ", cookie[1], '=', cookie[2])
      end
    else
      b += write(io, CLRF, string(key), b": ", string(value))
    end
  end

  if haskey(r.meta, "Content-Length")
    return b + write(io, CLRF, CLRF, r.data)
  end

  if T <: IO
    b += write(io, CLRF, b"Transfer-Encoding: chunked", CLRF, CLRF)
    while !eof(r.data)
      nb = bytesavailable(r.data)
      b += write(io, string(nb, base=16), CLRF, read(r.data, nb), CLRF)
    end
    return b + write(io, b"0", CLRF, CLRF)
  end

  bytes = buffer(r)
  b + write(io, CLRF, b"Content-Length: ", string(sizeof(bytes)), CLRF, CLRF, bytes)
end

buffer(r::Response{<:Union{AbstractString,Vector{UInt8}}}) = r.data
buffer(r::Response) = sprint(write, r.data)
