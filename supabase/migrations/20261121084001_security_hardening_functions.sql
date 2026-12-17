-- Signed-out visitors should not be able to burn coupon uses
revoke execute on function public.redeem_coupon(uuid) from public, anon;

-- Trigger functions are never meant to be called through the public API
revoke execute on function public.auto_assign_delivery_agent() from public, anon, authenticated;
revoke execute on function public.decrement_product_stock() from public, anon, authenticated;
revoke execute on function public.log_commission_rate_change() from public, anon, authenticated;
revoke execute on function public.notify_order_status_change() from public, anon, authenticated;
revoke execute on function public.notify_return_resolved() from public, anon, authenticated;
revoke execute on function public.notify_return_submitted() from public, anon, authenticated;
revoke execute on function public.notify_seller_new_order() from public, anon, authenticated;
revoke execute on function public.refresh_product_rating() from public, anon, authenticated;
revoke execute on function public.set_review_verified_purchase() from public, anon, authenticated;
revoke execute on function public.sync_delivery_status_to_order_status() from public, anon, authenticated;
revoke execute on function public.touch_conversation_on_message() from public, anon, authenticated;

-- Pin the search path on functions that had none
alter function public.notify_seller_new_order() set search_path = public, pg_temp;
alter function public.notify_return_submitted() set search_path = public, pg_temp;
alter function public.notify_return_resolved() set search_path = public, pg_temp;
alter function public.auto_assign_delivery_agent() set search_path = public, pg_temp;
alter function public.sync_delivery_status_to_order_status() set search_path = public, pg_temp;
alter function public.prevent_ledger_mutation() set search_path = public, pg_temp;;
