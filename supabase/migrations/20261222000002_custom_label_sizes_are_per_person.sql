-- The custom 4x6 label's sizes are each person's own.
--
-- The custom 4x6 (Products > Labels > Custom) printed its logo at a fixed 26mm and its words
-- at a fixed 9mm, top-aligned. People want the words bigger, the logo smaller or larger, and
-- the words centred in the space under the logo. What one person sets must not change the
-- label for anyone else, so it is a per-person setting, not a company one.
--
-- user_parameters already is that: one row per (user, parameter, facility), RLS user_owns_row
-- (user_id = auth.uid() and the user's company), the same store the bin card's "print
-- automatically" switch uses. Its parameter_id has an FK to standard_parameters, so the key
-- is registered here; the value is a small JSON object the app parses and clamps
-- (lib/labels/customLabelSettings.ts), stored as data_type 'text'.
--
-- Nothing in the 4x6's printing changes for a person who never touches the controls: the
-- registered default is the label as it printed until now.

begin;

insert into public.standard_parameters (parameters_id, parameter, text_value, data_type)
values ('custom_label_4x6',
        'Custom 4x6 label: logo size, text size and placement',
        '{"logoMm":26,"textMm":9,"vAlign":"top","hAlign":"center"}',
        'text')
on conflict (parameters_id) do update
  set parameter = excluded.parameter, data_type = excluded.data_type;

do $$
begin
  if not exists (select 1 from public.standard_parameters where parameters_id = 'custom_label_4x6') then
    raise exception 'custom_label_4x6 was not registered';
  end if;
end $$;

commit;
