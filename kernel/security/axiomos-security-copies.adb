package body AxiomOS.Security.Copies is
   use type U64;
   procedure Transfer (Space : Memory.Virtual.Address_Space; Address, Buffer, Length : U64;
                       To_User : Boolean; Result : out Status) is
      Cursor : U64 := Address;
      Done, Count, Physical, Offset : U64 := 0;
   begin
      Result := Success;
      if Length = 0 then return; end if;
      Result := Permission_Denied;
      if not Memory.Virtual.Check_User (Space, Address, Length, To_User, Resident => True) then return; end if;
      while Done < Length loop
         declare
            Mapping : Memory.Virtual.Mapping renames Space.Entries (Memory.Virtual.Lookup (Space, Cursor));
         begin
            Offset := Cursor - Mapping.Virtual_Base;
            Count := U64'Min (Length - Done, Mapping.Length - Offset);
            if Mapping.Frame_List /= 0 then
               Count := U64'Min (Count, Page_Size - Offset mod Page_Size);
            end if;
            Physical := Memory.Virtual.Backing_Address (Mapping, Offset);
            if To_User then Move (Physical, Buffer + Done, Count);
            else Move (Buffer + Done, Physical, Count); end if;
            Done := Done + Count;
            Cursor := Cursor + Count;
         end;
      end loop;
      Result := Success;
   end Transfer;
   procedure Read (Space : Memory.Virtual.Address_Space; Address : U64;
                   Buffer : out Bytes; Result : out Status) is
   begin
      Buffer := (others => 0);
      Transfer (Space, Address, Number (Buffer'Address), U64 (Buffer'Length), False, Result);
   end Read;
   procedure Write (Space : Memory.Virtual.Address_Space; Address : U64;
                    Buffer : Bytes; Result : out Status) is
   begin
      Transfer (Space, Address, Number (Buffer'Address), U64 (Buffer'Length), True, Result);
   end Write;
end AxiomOS.Security.Copies;
