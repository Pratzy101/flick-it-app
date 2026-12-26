// Unit tests for Flickit.Core: what the shared vectors can't reach (limits, strict JSON, tampering,
// counters, framing edge cases, key-agreement properties with random keys). Every public static
// method marked [Test] runs; a failure prints its name and reason, and the exit code is non-zero.
//   Tools/dotnet.sh run --project windows/Flickit.Core.Tests
using System.Reflection;
using Flickit.Core.Tests;

var tests = typeof(TestAttribute).Assembly.GetTypes()
    .SelectMany(type => type.GetMethods(BindingFlags.Public | BindingFlags.Static))
    .Where(method => method.GetCustomAttribute<TestAttribute>() is not null)
    .OrderBy(method => method.DeclaringType!.Name, StringComparer.Ordinal)
    .ThenBy(method => method.Name, StringComparer.Ordinal)
    .ToArray();

var failed = 0;
foreach (var test in tests)
{
    var name = $"{test.DeclaringType!.Name}.{test.Name}";
    try
    {
        if (test.Invoke(null, null) is Task task) await task;
    }
    catch (Exception error)
    {
        var reason = error is TargetInvocationException { InnerException: { } inner } ? inner : error;
        failed++;
        Console.WriteLine($"FAIL {name}: {reason.GetType().Name}: {reason.Message}");
    }
}
Console.WriteLine($"{tests.Length} tests, {failed} failed");
return failed == 0 && tests.Length > 0 ? 0 : 1;

namespace Flickit.Core.Tests
{
    [AttributeUsage(AttributeTargets.Method)]
    sealed class TestAttribute : Attribute;

    sealed class AssertionException(string message) : Exception(message);

    static class Assert
    {
        public static void True(bool condition, string what)
        {
            if (!condition) throw new AssertionException(what);
        }

        public static void Equal<T>(T expected, T actual, string what = "value")
        {
            if (!EqualityComparer<T>.Default.Equals(expected, actual))
            {
                throw new AssertionException($"{what}: expected {expected}, got {actual}");
            }
        }

        public static void Bytes(ReadOnlySpan<byte> expected, ReadOnlySpan<byte> actual, string what = "bytes")
        {
            if (!expected.SequenceEqual(actual))
            {
                throw new AssertionException($"{what}: expected {Convert.ToHexStringLower(expected)}, got {Convert.ToHexStringLower(actual)}");
            }
        }

        /// <summary>The action must throw <typeparamref name="T"/> (or a subclass) and nothing else.</summary>
        public static T Throws<T>(Action action, string what) where T : Exception
        {
            try
            {
                action();
            }
            catch (T expected)
            {
                return expected;
            }
            catch (Exception other)
            {
                throw new AssertionException($"{what}: expected {typeof(T).Name}, got {other.GetType().Name}: {other.Message}");
            }
            throw new AssertionException($"{what}: expected {typeof(T).Name}, nothing was thrown");
        }

        public static async Task<T> ThrowsAsync<T>(Func<Task> action, string what) where T : Exception
        {
            try
            {
                await action();
            }
            catch (T expected)
            {
                return expected;
            }
            catch (Exception other)
            {
                throw new AssertionException($"{what}: expected {typeof(T).Name}, got {other.GetType().Name}: {other.Message}");
            }
            throw new AssertionException($"{what}: expected {typeof(T).Name}, nothing was thrown");
        }
    }
}
