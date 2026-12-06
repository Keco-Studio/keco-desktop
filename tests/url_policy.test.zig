const std = @import("std");
const policy = @import("url_policy");

test "payment accepts only the exact Stripe checkout host" {
    try std.testing.expectEqual(policy.Decision.allow, try policy.classify("https://checkout.stripe.com/c/pay/cs_test", .payment));
    try std.testing.expectError(error.UrlDenied, policy.classify("https://checkout.stripe.com.evil.test/cs", .payment));
    try std.testing.expectError(error.UrlDenied, policy.classify("http://checkout.stripe.com/cs", .payment));
}

test "support accepts only the sales mailbox and optional subject" {
    try std.testing.expectEqual(policy.Decision.allow, try policy.classify("mailto:sales@keco.studio?subject=Enterprise%20plan", .support));
    try std.testing.expectError(error.UrlDenied, policy.classify("mailto:other@keco.studio", .support));
    try std.testing.expectError(error.UrlDenied, policy.classify("mailto:sales@keco.studio?body=secret", .support));
    try std.testing.expectError(error.InvalidUrl, policy.classify("mailto:sales@keco.studio?subject=Bad%2", .support));
    try std.testing.expectError(error.InvalidUrl, policy.classify("mailto:sales@keco.studio?subject=Bad%GG", .support));
    try std.testing.expectError(error.UrlDenied, policy.classify("mailto:sales@keco.studio?subject=Hello%0d%0aBcc%3aattacker%40example.com", .support));
    try std.testing.expectError(error.UrlDenied, policy.classify("mailto:sales@keco.studio?subject=Hello%26body%3dsecret", .support));
}

test "content allows known Supabase, confirms unknown HTTPS, and rejects the app origin" {
    try std.testing.expectEqual(policy.Decision.allow, try policy.classify("https://lulrcirmwwvvnupmwqcq.supabase.co/storage/v1/object/sign/a?token=secret", .content));
    const unknown = try policy.classify("https://docs.example.com/guide?secret=value", .content);
    try std.testing.expectEqualStrings("docs.example.com", unknown.confirm.hostname);
    try std.testing.expectError(error.UrlDenied, policy.classify("https://keco-studio-main.vercel.app/projects", .content));
}

test "content rejects unsafe syntax and oversized values" {
    try std.testing.expectError(error.InvalidUrl, policy.classify("https://user:pass@example.com/file", .content));
    try std.testing.expectError(error.UrlDenied, policy.classify("javascript:alert(1)", .content));
    try std.testing.expectError(error.InvalidUrl, policy.classify("https://example.com/has space", .content));
    const oversized = "https://example.com/" ++ ([_]u8{'a'} ** 8192);
    try std.testing.expectError(error.UrlTooLarge, policy.classify(oversized[0..], .content));
}

test "HTTPS authority accepts real IPv6 and bounded ports only" {
    const ipv6 = try policy.classify("https://[2001:db8::1]:443/guide", .content);
    try std.testing.expectEqualStrings("2001:db8::1", ipv6.confirm.hostname);
    try std.testing.expectError(error.InvalidUrl, policy.classify("https://[not-ipv6]/guide", .content));
    try std.testing.expectError(error.InvalidUrl, policy.classify("https://[2001:db8::1]garbage/guide", .content));
    try std.testing.expectError(error.InvalidUrl, policy.classify("https://example.com:0/guide", .content));
    try std.testing.expectError(error.InvalidUrl, policy.classify("https://example.com:65536/guide", .content));
}
