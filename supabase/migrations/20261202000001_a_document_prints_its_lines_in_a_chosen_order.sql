-- A document prints its lines in a chosen order.
--
-- The invoice, the packing slip, the emailed PDF and the bulk print all come
-- off buildInvoicePayloadForOrder, whose order_details read had no ORDER BY at
-- all. The line order was therefore the heap order: roughly insertion order on
-- a fresh order, but an UPDATE rewrites the row and moves it, so a revised
-- order printed its lines in a different order than it had the day before.
--
-- The app now sorts them (lib/orders/documentLineOrder.ts), largest size first
-- and alphabetical inside each size group by default, which is the order
-- somebody packing a box works down the page in. This migration is what makes
-- that choice SETTABLE: Configuration renders a parameter row only when
-- standard_parameters has one, so without this insert the setting exists in the
-- code and is invisible on the screen.
--
-- Values are 'size' | 'name' | 'quantity', matching asDocumentLineOrder().
-- Short and readable on purpose: Configuration prints the STORED STRING beside
-- the parameter name, so a slug here is a slug on the roaster's screen.
--
-- No company_parameters back-fill. Absent means nobody has chosen, and the
-- loader's own fallback is this same default, so every tenant gets
-- largest-size-first and the row reads DEFAULT until somebody changes it.
-- Seeding 70-odd override rows would instead freeze today's default as each
-- tenant's explicit answer.
--
-- No new permission key: the row rides the existing Configuration parameters
-- editor, which is already gated (upsertParameter / resetParameter). A key of
-- its own would be a second gate on the same screen.

insert into public.standard_parameters (parameters_id, parameter, text_value, data_type)
values (
  'document_line_order',
  'Invoice and packing slip line order',
  'size',
  'text'
)
on conflict (parameters_id) do update
  set parameter  = excluded.parameter,
      text_value = excluded.text_value,
      data_type  = excluded.data_type;
