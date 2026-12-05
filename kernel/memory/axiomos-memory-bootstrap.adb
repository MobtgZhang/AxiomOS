with AxiomOS.Raw;
package body AxiomOS.Memory.Bootstrap is
   use type U32, U64;
   Emergency_Pages : constant := 256;
   procedure Import_Map (Info : Boot.Protocol.Boot_Info; Identity_Limit : U64;
                         Pages : in out Physical.Allocator; Result : out Status) is
      Cursor, Base, Count : U64;
   begin
      Result := Invalid_Argument;
      if not Boot.Protocol.Valid (Info) or else not Aligned (Identity_Limit, Page_Size) then return; end if;
      Physical.Reset (Pages);
      for I in 0 .. Info.Memory_Map_Size / Info.Descriptor_Size - 1 loop
         Cursor := Info.Memory_Map + I * Info.Descriptor_Size;
         -- Import ONLY EfiConventionalMemory. Loader, runtime, ACPI, MMIO,
         -- handoff buffers, kernel and stack therefore remain reserved.
         if Raw.Load32 (Cursor) = 7 then
            Base := Raw.Load64 (Cursor + 8);
            Count := Raw.Load64 (Cursor + 24);
            if Base = 0 and then Count > 0 then Base := Page_Size; Count := Count - 1; end if;
            if Count > 0 and then Base < Identity_Limit then
               if not Aligned (Base, Page_Size) then Result := Corrupt; return; end if;
               Count := U64'Min (Count, (Identity_Limit - Base) / Page_Size);
               Physical.Add_Region (Pages, Base, Count * Page_Size, Result, In_Place => Count > 16);
               if Result /= Success then return; end if;
            end if;
         end if;
      end loop;
      Pages.Emergency_Reserve := Emergency_Pages;
      Result := (if Pages.Available > 0 then Success else Out_Of_Memory);
   end Import_Map;
end AxiomOS.Memory.Bootstrap;
