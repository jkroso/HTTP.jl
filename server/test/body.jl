# The server's request bodies: a handler reads only its own request's body,
# and what it leaves unread doesn't spoil the next request on the connection.
# Run from the repo root: julia -e 'using Kip; include("server/test/body.jl")'
using Test
@use Sockets
@use ".." serve Request Response DRAIN_LIMIT

handler(req) = begin
  p = string(req.uri.path)
  p == "/ignore" && return Response(200, "ignored")
  p == "/echo" && return Response(200, String(read(req.data)))
  p == "/three" && return Response(200, String(read(req.data, 3)))
  p == "/bytes" && return Response(200, String([read(req.data, UInt8) for _ in 1:2]))
  Response(404, "")
end

const PORT = 9400 + rand(0:400)
const SERVER = serve(handler, PORT, "127.0.0.1")
sleep(0.2)

"Read one response off `sock`: its status, its headers (lowercase names) and its body"
answer(sock) = begin
  status = parse(Int, split(readline(sock))[2])
  headers = Dict{String,String}()
  for line in eachline(sock)
    isempty(line) && break
    k, v = split(line, ": "; limit=2)
    headers[lowercase(k)] = v
  end
  (status, headers, String(read(sock, parse(Int, headers["content-length"]))))
end

post(path, body; extra="") = "POST $path HTTP/1.1\r\nHost: x\r\n$(extra)Content-Length: $(sizeof(body))\r\n\r\n$body"
get_(path) = "GET $path HTTP/1.1\r\nHost: x\r\n\r\n"

"Send `requests` on one connection, and read `n` answers"
exchange(requests...; n=length(requests)) = begin
  sock = Sockets.connect("127.0.0.1", PORT)
  write(sock, requests...)
  out = [answer(sock) for _ in 1:n]
  (out, sock)
end

@testset "request bodies" begin
  @testset "a handler that doesn't read the body" begin
    (a, b), sock = exchange(post("/ignore", "{}"), get_("/echo"))
    @test a[1] == 200 && a[3] == "ignored"
    @test b[1] == 200 && b[3] == ""
    close(sock)
  end

  @testset "a body ends where it ends" begin
    (a, b), sock = exchange(post("/echo", "hello"), post("/echo", "world"))
    @test a[3] == "hello" && b[3] == "world"
    close(sock)
  end

  @testset "a handler that reads part of the body" begin
    (a, b, c), sock = exchange(post("/three", "abcdef"), post("/bytes", "xyz"), get_("/echo"))
    @test a[3] == "abc" && b[3] == "xy" && c[3] == ""
    close(sock)
  end

  @testset "chunked bodies" begin
    chunked = "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" *
              "5;name=value\r\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: 1\r\n\r\n"
    unread = replace(chunked, "/echo" => "/ignore")
    (a, b, c), sock = exchange(chunked, unread, post("/echo", "next"))
    @test a[3] == "hello world"
    @test b[3] == "ignored"
    @test c[3] == "next"
    close(sock)
  end

  @testset "a big body that nobody reads closes the connection" begin
    big = "x"^(DRAIN_LIMIT + 10)
    (a,), sock = exchange(post("/ignore", big), get_("/echo"); n=1)
    @test a[1] == 200 && a[2]["connection"] == "close"
    # The second request got no answer. With bytes it never read, the server's
    # side resets the connection instead of ending it.
    @test try eof(sock) catch e; e isa Base.IOError && occursin("reset", sprint(showerror, e)) end
    close(sock)
    # One the handler reads keeps the connection
    (a, b), sock = exchange(post("/echo", big), get_("/echo"))
    @test length(a[3]) == length(big) && !haskey(a[2], "connection") && b[1] == 200
    close(sock)
  end

  @testset "Expect: 100-continue, with a body that nobody reads" begin
    sock = Sockets.connect("127.0.0.1", PORT)
    write(sock, "POST /ignore HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n")
    a = answer(sock)
    @test a[3] == "ignored" && a[2]["connection"] == "close"
    close(sock)
  end

  @testset "Request from a string" begin
    r = Request("POST /x HTTP/1.1\r\nContent-Length: 3\r\n\r\nabcdef")
    @test String(read(r.data)) == "abc"
    @test eof(r.data)
    r = Request("GET /x HTTP/1.1\r\n\r\nleftover")
    @test isempty(read(r.data)) && eof(r.data)
    r = Request("POST /x HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello")
    @test read(r.data, String) == "hello"
    r = Request("POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n")
    @test readline(r.data) == "abc"
  end
end

close(SERVER)
