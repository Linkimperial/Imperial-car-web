-- LNK Imperial Logistics: Car Sales replaces Freight on the website (27 Dec 2026),
-- and the address now mentions Ibadan Airport.
-- Run once in Supabase > SQL Editor (New query > paste all > Run). Safe to run more than once.
-- Old freight requests stay in the database and still show in Admin.

-- 1. Allow the new service type on bookings
alter table public.bookings drop constraint if exists bookings_service_type_check;
alter table public.bookings add constraint bookings_service_type_check
  check (service_type in ('vehicle-hiring', 'car-sales', 'freight-logistics', 'car-detailing', 'supply-chain', 'general'));

-- 2. Address with the airport landmark (shown on the website and in emails)
update public.website_settings
   set value = 'Block 3, Jeje Bus Stop, Beside Total Gas Station, Ife-Ibadan Express Road, Alakia, Ibadan, Oyo State, Nigeria (a few minutes from Ibadan Airport).'
 where key = 'address';

-- 3. Booking form: accept car purchase enquiries (car wanted + condition; no date needed)
create or replace function public.submit_booking(payload jsonb)
returns jsonb
language plpgsql volatile security definer set search_path = public, extensions
as $$
declare
  today date := (now() at time zone 'Africa/Lagos')::date;
  svc text := public._clean(payload, 'service_type', 40);
  v_name text := public._clean(payload, 'full_name', 120);
  v_phone text := public.normalise_ng_phone(public._clean(payload, 'phone', 25));
  v_email text := lower(public._clean(payload, 'email', 160));
  v_pickup text := public._clean(payload, 'pickup_location', 240);
  v_dest text := public._clean(payload, 'destination', 240);
  v_goods text := public._clean(payload, 'goods_description', 2000);
  v_vehicle text := public._clean(payload, 'vehicle_category', 80);
  v_pkg text := public._clean(payload, 'detailing_package', 120);
  v_vdetails text := public._clean(payload, 'vehicle_details', 160);
  v_enqcat text := public._clean(payload, 'enquiry_category', 120);
  v_date date; v_time time; v_return date; v_pass int; v_rtime time; v_hours int;
  v_driver text := public._clean(payload, 'driver_required', 10);
  v_resp text := coalesce(public._clean(payload, 'response_method', 20), 'Phone call');
  v_ref text; recent int; attempts int := 0;
begin
  if svc is null or svc not in ('vehicle-hiring', 'car-sales', 'freight-logistics', 'car-detailing', 'supply-chain', 'general') then
    raise exception 'Please choose a valid service.' using errcode = '22023';
  end if;
  if v_name is null or char_length(v_name) < 2 then raise exception 'Please enter your full name.' using errcode = '22023'; end if;
  if v_phone is null or not public.valid_ng_phone(v_phone) then raise exception 'Please enter a valid Nigerian phone number.' using errcode = '22023'; end if;
  if v_email is not null and v_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$' then raise exception 'Please enter a valid email address.' using errcode = '22023'; end if;
  if v_resp not in ('Phone call', 'WhatsApp', 'Email') then v_resp := 'Phone call'; end if;
  if v_resp = 'Email' and v_email is null then raise exception 'Please add an email address to receive an email response.' using errcode = '22023'; end if;
  if svc = 'vehicle-hiring' and v_email is null then raise exception 'Please add your email address so we can send your booking confirmation.' using errcode = '22023'; end if;
  if v_driver is not null and v_driver not in ('Yes', 'No', 'Not sure') then v_driver := null; end if;

  begin
    v_date := nullif(payload ->> 'preferred_date', '')::date;
    v_return := nullif(payload ->> 'return_date', '')::date;
    v_time := nullif(payload ->> 'preferred_time', '')::time;
    v_pass := nullif(payload ->> 'passengers', '')::int;
    v_rtime := nullif(payload ->> 'return_time', '')::time;
    v_hours := nullif(payload ->> 'hire_hours', '')::int;
  exception when others then
    raise exception 'Please check the dates, time and number of passengers.' using errcode = '22023';
  end;
  if v_date is not null and v_date < today then raise exception 'The preferred date cannot be in the past.' using errcode = '22023'; end if;
  if v_return is not null and v_return < today then raise exception 'The return date cannot be in the past.' using errcode = '22023'; end if;
  if v_return is not null and v_date is not null and v_return < v_date then raise exception 'The return date cannot be before the pickup date.' using errcode = '22023'; end if;
  if v_hours is not null and (v_hours < 1 or v_hours > 24) then raise exception 'Number of hours must be between 1 and 24.' using errcode = '22023'; end if;
  if v_pass is not null and (v_pass < 1 or v_pass > 60) then raise exception 'Number of passengers must be between 1 and 60.' using errcode = '22023'; end if;

  -- Service-specific requirements
  if svc not in ('general', 'car-sales') and v_date is null then raise exception 'Please choose a preferred date.' using errcode = '22023'; end if;
  if svc = 'vehicle-hiring' and (v_vehicle is null or v_pickup is null or v_return is null) then
    raise exception 'Vehicle hiring requests need a vehicle category, pickup location and return date.' using errcode = '22023'; end if;
  if svc = 'freight-logistics' and (v_pickup is null or v_dest is null or v_goods is null) then
    raise exception 'Freight requests need a collection location, destination and description of goods.' using errcode = '22023'; end if;
  if svc = 'car-detailing' and (v_pkg is null or v_vdetails is null or v_pickup is null) then
    raise exception 'Detailing requests need a service type, vehicle details and location.' using errcode = '22023'; end if;
  if svc = 'car-sales' and v_vdetails is null then
    raise exception 'Please tell us the car you are looking for (make, model and year).' using errcode = '22023'; end if;
  if svc = 'car-sales' and v_enqcat is null then
    raise exception 'Please choose the condition of the car you want.' using errcode = '22023'; end if;
  if svc = 'supply-chain' and v_enqcat is null then
    raise exception 'Please choose your supply chain requirement.' using errcode = '22023'; end if;

  -- Basic abuse protection: max 5 requests per phone number per hour
  select count(*) into recent from public.bookings where phone = v_phone and created_at > now() - interval '1 hour';
  if recent >= 5 then raise exception 'Too many requests from this phone number. Please call or WhatsApp us instead.' using errcode = '22023'; end if;

  loop
    attempts := attempts + 1;
    v_ref := public.generate_reference('LNK');
    begin
      insert into public.bookings (
        reference, service_type, full_name, phone, email, vehicle_category, company_name, enquiry_category,
        detailing_package, vehicle_details, pickup_location, destination, goods_description,
        preferred_date, preferred_time, return_date, passengers, driver_required, notes, response_method, source_page,
        payment_status, payment_method, return_time, hire_hours)
      values (
        v_ref, svc, v_name, v_phone, v_email,
        case when svc = 'vehicle-hiring' then v_vehicle end,
        case when svc = 'supply-chain' then public._clean(payload, 'company_name', 160) end,
        case when svc in ('supply-chain', 'car-sales') then v_enqcat end,
        case when svc = 'car-detailing' then v_pkg end,
        case when svc in ('car-detailing', 'car-sales') then v_vdetails end,
        v_pickup, v_dest, v_goods, v_date,
        case when svc in ('vehicle-hiring', 'freight-logistics', 'car-detailing') then v_time end,
        case when svc = 'vehicle-hiring' then v_return end,
        case when svc = 'vehicle-hiring' then v_pass end,
        case when svc = 'vehicle-hiring' then v_driver end,
        public._clean(payload, 'notes', 2000), v_resp, public._clean(payload, 'source_page', 200),
        case when svc = 'vehicle-hiring' then 'awaiting_payment' else 'not_required' end,
        case when svc = 'vehicle-hiring' then 'bank_transfer' end,
        case when svc = 'vehicle-hiring' then v_rtime end,
        case when svc = 'vehicle-hiring' then v_hours end);
      exit;
    exception when unique_violation then
      if attempts > 5 then raise; end if;
    end;
  end loop;

  return jsonb_build_object('reference', v_ref, 'status', 'new');
end $$;

grant execute on function public.submit_booking(jsonb) to anon, authenticated;
