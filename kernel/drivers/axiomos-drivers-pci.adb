with AxiomOS.Firmware.ACPI.Tables;
with AxiomOS.Raw;
package body AxiomOS.Drivers.PCI is
   use type U8, U16, U32, U64;
   procedure Enumerate (Info : Boot.Protocol.Boot_Info; Result : out Status) is
      MCFG, Base, P, Table_Size : U64;
      First, Last : U8;
      Vendor : U16;
   begin
      Firmware.ACPI.Tables.Find (Info.ACPI, 16#4746434D#, MCFG, Result);
      if Result /= Success then return; end if;
      Table_Size := U64 (Raw.Load32 (MCFG + 4));
      if Table_Size < 60 or else (Table_Size - 44) mod 16 /= 0 then Result := Corrupt; return; end if;
      for Region in 0 .. (Table_Size - 44) / 16 - 1 loop
         P := MCFG + 44 + Region * 16;
         Base := Raw.Load64 (P); First := Raw.Load8 (P + 10); Last := Raw.Load8 (P + 11);
         if Last < First or else Base = 0 or else
           not Fits (Base, (U64 (Last) + 1) * 2 ** 20) then Result := Corrupt; return; end if;
         for Bus in First .. Last loop
            for D in 0 .. 31 loop
               for F in 0 .. 7 loop
                  P := Base + U64 (Bus) * 2 ** 20 + U64 (D) * 32768 + U64 (F) * 4096;
                  Vendor := Raw.Load16 (P);
                  if Vendor = 16#FFFF# then
                     exit when F = 0;
                  else
                     Visit (P, Vendor, Raw.Load16 (P + 2), Result);
                     if Result /= Success then return; end if;
                  end if;
                  if F = 0 and then (Raw.Load8 (P + 14) and 128) = 0 then exit; end if;
               end loop;
            end loop;
         end loop;
      end loop;
   end Enumerate;

   procedure Virtio_Resources (Config : U64; Common, Notify, Device_Config, ISR : out U64;
                                     Multiplier : out U32; Notify_Size : out U64;
                                     Result : out Status; Min_Device_Config : U64 := 0) is
      P, Cap, BAR, Address, Offset, Size : U64;
      Kind, Index : U8;
      Seen : array (Natural range 0 .. 255) of Boolean := (others => False);
   begin
      Common := 0; Notify := 0; Device_Config := 0; Multiplier := 0;
      Notify_Size := 0; ISR := 0;
      Result := Invalid_Argument;
      if Config = 0 or else not Aligned (Config, 4096) then return; end if;
      if (Raw.Load16 (Config + 6) and 16) = 0 then Result := Unsupported; return; end if;
      Cap := U64 (Raw.Load8 (Config + 16#34#));
      for N in 1 .. 48 loop
         exit when Cap = 0;
         if Cap < 64 or else Cap > 252 or else Cap mod 4 /= 0 or else Seen (Natural (Cap)) then Result := Corrupt; return; end if;
         Seen (Natural (Cap)) := True;
         P := Config + Cap;
         if Raw.Load8 (P) = 9 and then Raw.Load8 (P + 2) >= 16 then
            if U64 (Raw.Load8 (P + 2)) > 256 - Cap then Result := Corrupt; return; end if;
            Kind := Raw.Load8 (P + 3); Index := Raw.Load8 (P + 4);
            if Kind in 1 | 2 | 3 or else (Kind = 4 and then Min_Device_Config /= 0) then
            if Index > 5 then Result := Corrupt; return; end if;
            BAR := U64 (Raw.Load32 (Config + 16 + U64 (Index) * 4));
            if (BAR and 1) /= 0 then Result := Unsupported; return; end if;
            Address := BAR and 16#FFFF_FFF0#;
            if (BAR and 6) = 4 then
               if Index = 5 then Result := Corrupt; return; end if;
               Address := Address + U64 (Raw.Load32 (Config + 20 + U64 (Index) * 4)) * 2 ** 32;
            end if;
            Offset := U64 (Raw.Load32 (P + 8)); Size := U64 (Raw.Load32 (P + 12));
            if (Kind = 1 and then (Size < 56 or Offset mod 4 /= 0)) or else
              (Kind = 2 and then (Size < 2 or Offset mod 2 /= 0)) or else
              (Kind = 4 and then (Size < Min_Device_Config or Offset mod 4 /= 0)) then Result := Corrupt; return; end if;
            if Address = 0 or else Size = 0 or else not Fits (Address, Offset + Size) then
               Result := Corrupt; return;
            end if;
            case Kind is
               when 1 =>
                  if Common /= 0 then Result := Corrupt; return; end if;
                  Common := Address + Offset;
               when 2 =>
                  if Raw.Load8 (P + 2) < 20 then Result := Corrupt; return; end if;
                  if Notify /= 0 then Result := Corrupt; return; end if;
                  Notify := Address + Offset; Notify_Size := Size; Multiplier := Raw.Load32 (P + 16);
               when 3 =>
                  if ISR /= 0 then Result := Corrupt; return; end if;
                  ISR := Address + Offset;
               when 4 =>
                  if Device_Config /= 0 then Result := Corrupt; return; end if;
                  Device_Config := Address + Offset;
               when others => null;
            end case;
            end if;
         end if;
         Cap := U64 (Raw.Load8 (P + 1));
      end loop;
      if Cap /= 0 then Result := Corrupt; return; end if;
      if Common = 0 or Notify = 0 or (Min_Device_Config /= 0 and then Device_Config = 0) then
         Result := Unsupported; return;
      end if;
      Result := Success;
   end Virtio_Resources;
   procedure Find_MSIX (Config : U64; Capability, Table : out U64; Result : out Status) is
      Offset : U64 := U64 (Raw.Load8 (Config + 16#34#));
      Cap_Address, BAR, Address, Table_Info, Index : U64;
   begin
      Capability := 0; Table := 0; Result := Unsupported;
      for Step in 1 .. 48 loop
         if Offset = 0 then return; end if;
         if Offset < 64 or else Offset > 252 or else Offset mod 4 /= 0 then Result := Corrupt; return; end if;
         Cap_Address := Config + Offset;
         if Raw.Load8 (Cap_Address) = 16#11# then
            Result := Corrupt;
            if Offset > 244 then return; end if;
            Table_Info := U64 (Raw.Load32 (Cap_Address + 4));
            Index := Table_Info and 7;
            if Index > 5 then return; end if;
            BAR := U64 (Raw.Load32 (Config + 16 + Index * 4));
            if (BAR and 1) /= 0 then return; end if;
            Address := BAR and 16#FFFF_FFF0#;
            if (BAR and 6) = 4 then
               if Index = 5 then return; end if;
               Address := Address + U64 (Raw.Load32 (Config + 20 + Index * 4)) * 2 ** 32;
            elsif (BAR and 6) /= 0 then return;
            end if;
            if Address = 0 or else not Fits (Address, (Table_Info and not U64 (7)) + 16) then return; end if;
            Capability := Cap_Address; Table := Address + (Table_Info and not U64 (7));
            Result := Success; return;
         end if;
         Offset := U64 (Raw.Load8 (Cap_Address + 1));
      end loop;
      Result := Corrupt;
   end Find_MSIX;
end AxiomOS.Drivers.PCI;
