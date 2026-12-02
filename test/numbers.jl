@testset "Numeric representation" begin
    @testset "decimal numbers" begin
        # Decimal numbers are accepted; hexadecimal, Inf, and NaN are rejected
        # in network data, noise data, reference impedances, and R.
        data = "1.0 0.5 0.1\n2.0 0.4 0.2\n"
        v2text(reference) = "[Version] 2.0\n# GHz S RI R 50\n[Number of Ports] 1\n[Number of Frequencies] 2\n[Reference] $(reference)\n[Network Data]\n" * data * "[End]\n"
        twoport = "# GHz S MA R 50\n2 .95 -26 3.57 157 .04 76 .66 -14\n22 .60 -144 1.30 40 .14 40 .56 -85\n"
        for (text, token) in [("# GHz S RI R 50\n1.0 0x1p-1 0.1\n", "0x1p-1"), ("# GHz S RI R 50\n1.0 inf 0.1\n", "inf"),
                ("# GHz S RI R 50\n1.0 0.5 NaN\n", "NaN"), (twoport * "4 .7 .64 inf .38\n", "inf"), (v2text("0x32"), "0x32"), (v2text("Inf"), "Inf")]
            @test_throws ErrorException Touchstone.touchstone_parse(IOBuffer(text))
            @test occursin("\"$(lowercase(token))\" is not a decimal number", lowercase(sprint(showerror, try Touchstone.touchstone_parse(IOBuffer(text)) catch e; e end)))
        end
        @test_throws ErrorException Touchstone.touchstone_parse(IOBuffer("# GHz S RI R 0x32\n" * data))
        # Decimal forms use the same values.
        @test Touchstone.touchstone_parse(IOBuffer("# GHz S RI R 5e1\n1 +.5 -1E-1\n2. 4e-1 0.2\n")).N == Touchstone.touchstone_parse(IOBuffer("# GHz S RI R 50\n" * "1.0 0.5 -0.1\n2.0 0.4 0.2\n")).N
    end

    @testset "Decimal grammar" begin
        for good in ("0","-0.0","+.5","1.","123e-5",".123E+4")
            @test Touchstone.isdecimal(good)
        end
        for bad in ("","+",".","1e","1e+","NaN","Inf","0x1p-1","1\n","1 2","١")
            @test !Touchstone.isdecimal(bad)
        end
        # Exhaustive short-token agreement with the independent grammar.
        grammar = r"^[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?$"
        alphabet = ('0','1','.','e','+','-','x')
        mismatches = String[]
        for n in 1:5, chars in Iterators.product(ntuple(_->alphabet,n)...)
            token = join(chars)
            Touchstone.isdecimal(token) == occursin(grammar,token) || push!(mismatches,token)
        end
        @test isempty(mismatches)
    end

    @testset "IO display context cannot truncate numeric metadata" begin
        f = [1e9,2e9]; N = fill(0.123456789012345 + 0.234567890123456im,2,2,2)
        noise = [1.123456789012345, 0.234567890123456, 0.345678901234567,
            12.3456789012345, 23.4567890123456]
        for version in (1.0,2.0)
            options = (;version, R=51.23456789012345, noisedata=noise, format="RI")
            expected = written(f,N;options...)
            io = IOBuffer()
            Touchstone.touchstone_write(IOContext(io,:compact=>true,:limit=>true),f,N;options...)
            @test String(take!(io)) == expected
        end
    end

    @testset "Reusable decimal formatting matches Base" begin
        io = IOBuffer()
        digits = Vector{UInt8}(undef, Base.Ryu.neededdigits(Float64))
        values = [0.0, -0.0, nextfloat(0.0), -nextfloat(0.0), floatmin(Float64),
            floatmax(Float64), -floatmax(Float64), 1e-300, 1e300, 1.0, -1.0]
        # A deterministic sample across exponent and mantissa bit patterns,
        # including subnormal numbers, without an additional test dependency.
        bits = UInt64(1)
        for _ in 1:4096
            bits = bits * 0x5851f42d4c957f2d + 0x14057b7ef767814f
            x = reinterpret(Float64,bits)
            isfinite(x) && push!(values,x)
        end
        for x in values
            Touchstone.writefloat(io,x,digits)
            text = String(take!(io))
            @test text == string(x)
            @test isequal(parse(Float64,text),x)
        end
    end

    @testset "Numeric input conversion" begin
        tiny = big"1e-500"
        for version in (1.0, 2.0)
            for f in ([tiny], [-tiny], [big"1e500"], [BigFloat(NaN)])
                untouched(io -> Touchstone.touchstone_write(io, f, ones(ComplexF64,1,1,1);
                    version, frequencyunit="Hz", format="RI"))
                @test_throws ErrorException Touchstone.touchstone_file(f, ones(ComplexF64,1,1,1);
                    version, frequencyunit="Hz", format="RI")
            end
            for z in (tiny, -tiny, complex(tiny, 1), complex(1, -tiny), big"1e500")
                untouched(io -> Touchstone.touchstone_write(io, [1.0], fill(z,1,1,1);
                    version, frequencyunit="Hz", format="RI"))
                @test_throws ErrorException Touchstone.touchstone_file([1.0], fill(z,1,1,1);
                    version, frequencyunit="Hz", format="RI")
            end
        end
        # Exact zero, representable subnormals, and ordinary rounding remain valid.
        for x in (BigFloat(0), BigFloat(-0.0), BigFloat(nextfloat(0.0)),
                  big"0.1", big(1)//big(3), Float32(0.25))
            z = complex(x, -x)
            ts = Touchstone.touchstone_file([abs(x)], fill(z,1,1,1); frequencyunit="Hz", format="RI")
            @test isequal(ts.f[1], Float64(abs(x)))
            @test isequal(ts.N[1], ComplexF64(z))
            io = IOBuffer(); Touchstone.touchstone_write(io, ts)
            parsed = Touchstone.touchstone_parse(IOBuffer(take!(io)))
            @test isequal(parsed.N, ts.N)
        end
    end

    @testset "Undefined network values (allownan)" begin
        # Some field solvers write `nan` for a network value that is undefined
        # at one frequency. `allownan=true` reads such a value as NaN; the
        # default continues to reject it. Frequencies, noise data, option-line
        # and reference values, and `inf` are rejected in both cases.
        oneport = "# GHz S MA R 50\n1.0 0.5 10\n2.0   nan   nan\n3.0 0.3 30\n"
        @test_throws ErrorException("\"nan\" is not a decimal number, on the line: 2.0   nan   nan") parsefile(oneport)
        ts = Touchstone.touchstone_parse(IOBuffer(oneport); allownan=true)
        @test ts.f == [1e9, 2e9, 3e9]
        @test ts.numberofports == 1 && ts.numberoffrequencies == 3
        @test isequal(ts.N[1,1,2], complex(NaN, NaN))
        # The other frequencies are unaffected.
        finite = parsefile("# GHz S MA R 50\n1.0 0.5 10\n3.0 0.3 30\n")
        @test ts.N[:,:,[1,3]] == finite.N

        # The token is case insensitive and may carry a sign; one undefined
        # component makes the complex entry undefined in every representation.
        for format in ("RI", "MA", "DB"), (a, b) in (("NaN", "0.1"), ("0.1", "-nan"), ("+NAN", "nan"))
            parsed = Touchstone.touchstone_parse(IOBuffer("# GHz S $format R 50\n1.0 $a $b\n"); allownan=true)
            @test isequal(parsed.N[1], complex(NaN, NaN))
        end

        # Normalized parameters, two-port order, version 2 records and
        # triangular matrices keep the position of the undefined entry.
        z = Touchstone.touchstone_parse(IOBuffer("# GHz Z RI R 50\n1.0 nan nan\n2.0 2 0\n"); allownan=true)
        @test isequal(z.N[1], complex(NaN, NaN)) && z.N[2] == 100
        twoport = Touchstone.touchstone_parse(IOBuffer("# GHz S RI R 50\n1 .1 0 nan nan .3 0 .4 0\n"); allownan=true)
        @test isequal(twoport.N[2,1,1], complex(NaN, NaN))
        @test twoport.N[[1,3,4]] == [.1, .3, .4]
        v2 = "[Version] 2.0\n# GHz S RI R 50\n[Number of Ports] 2\n[Two-Port Data Order] 12_21\n[Number of Frequencies] 1\n[Matrix Format] Lower\n[Network Data]\n1 .1 0\nnan nan .4 0\n[End]\n"
        @test_throws ErrorException parsefile(v2)
        lower = Touchstone.touchstone_parse(IOBuffer(v2); allownan=true)
        @test isequal(lower.N[2,1,1], complex(NaN, NaN)) && isequal(lower.N[1,2,1], complex(NaN, NaN))
        @test lower.N[1,1,1] == .1 && lower.N[2,2,1] == .4

        # touchstone_load accepts the same keyword.
        mktempdir() do dir
            file = joinpath(dir, "undefined.s1p")
            write(file, oneport)
            @test_throws ErrorException touchstone_load(file)
            @test isequal(touchstone_load(file; allownan=true).N, ts.N)
        end

        # Only network parameter values may be undefined.
        noise = "# GHz S MA R 50\n2 .95 -26 3.57 157 .04 76 .66 -14\n22 .60 -144 1.30 40 .14 40 .56 -85\n"
        for (text, message) in [
                ("# GHz S RI R 50\nnan 0.5 0.1\n2.0 0.4 0.2\n", "The network data frequency NaN is not a finite, nonnegative number on the line: nan 0.5 0.1"),
                ("# GHz S RI R 50\n1.0 inf 0.1\n", "\"inf\" is not a decimal number, on the line: 1.0 inf 0.1"),
                ("# GHz S RI R 50\n1.0 nano 0.1\n", "\"nano\" is not a decimal number, on the line: 1.0 nano 0.1"),
                (noise * "4 .7 nan 69 .38\n", "\"nan\" is not a decimal number, on the line: 4 .7 nan 69 .38"),
                ("# GHz S RI R nan\n1.0 0.5 0.1\n", "R in the option line must be followed by a positive number of ohms: # ghz s ri r nan")]
            @test_throws ErrorException(message) Touchstone.touchstone_parse(IOBuffer(text); allownan=true)
        end

        # An undefined value is readable but is not written back.
        untouched(io -> Touchstone.touchstone_write(io, ts))
    end
end
