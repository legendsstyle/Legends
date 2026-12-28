-- Retire the unused WhatsApp campaigns feature. Preserve any prior consent records
-- privately; the public customer and admin APIs are no longer callable.
revoke all on function public.wallet_marketing_preference(text,text) from public, anon, authenticated;
revoke all on function public.wallet_admin_marketing_list() from public, anon, authenticated;
revoke all on function public.wallet_admin_marketing_update(uuid,text) from public, anon, authenticated;
revoke all on legends_wallet.marketing_preferences from public, anon, authenticated;