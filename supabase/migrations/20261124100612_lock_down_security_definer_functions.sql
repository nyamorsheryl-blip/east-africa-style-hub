-- Internal helpers: only called from other SECURITY DEFINER functions (place_order, process_order_commissions)
revoke execute on function public.convert_cents(bigint, text, text) from public, anon, authenticated;
revoke execute on function public.effective_commission(uuid, uuid, timestamptz) from public, anon, authenticated;
revoke execute on function public.quote_commission(bigint, uuid, uuid, timestamptz) from public, anon, authenticated;
grant execute on function public.convert_cents(bigint, text, text) to service_role;
grant execute on function public.effective_commission(uuid, uuid, timestamptz) to service_role;
grant execute on function public.quote_commission(bigint, uuid, uuid, timestamptz) to service_role;

-- Coupon redemption only happens inside place_order; users must not be able to burn coupon uses directly
revoke execute on function public.redeem_coupon(uuid) from public, anon, authenticated;
grant execute on function public.redeem_coupon(uuid) to service_role;

-- Coupon checks need a signed-in user (the cart is signed-in only)
revoke execute on function public.validate_coupon(text, uuid[]) from public, anon;
grant execute on function public.validate_coupon(text, uuid[]) to authenticated, service_role;;
