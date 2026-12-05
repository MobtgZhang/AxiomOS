package body AxiomOS.Memory.VMA is
   use type U64;

   procedure Initialize (Item : in out Table) is
   begin
      for A of Item.Entries loop
         A := (Used => False, others => <>);
      end loop;
   end Initialize;

   function Areas (Item : Table) return Natural is
      Total : Natural := 0;
   begin
      for A of Item.Entries loop
         if A.Used then Total := Total + 1; end if;
      end loop;
      return Total;
   end Areas;

   function Find (Item : Table; Address : U64) return Natural is
   begin
      for I in Item.Entries'Range loop
         if Item.Entries (I).Used and then
           Address >= Item.Entries (I).Base and then
           Address < Item.Entries (I).Base + Item.Entries (I).Length
         then
            return I;
         end if;
      end loop;
      return 0;
   end Find;

   procedure Map (Item : in out Table; Base, Length : U64;
                  Rights : Memory.Virtual.Permissions; Backing : Kind;
                  Node, Offset : U64; Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Base = 0 or else Length = 0 or else
        Base mod Page_Size /= 0 or else Length mod Page_Size /= 0
      then
         return;
      end if;
      --  Reject overflow and any overlap with existing areas.
      if Base + Length < Base then return; end if;
      for A of Item.Entries loop
         if A.Used and then Base < A.Base + A.Length and then
           A.Base < Base + Length
         then
            Result := Already_Exists;
            return;
         end if;
      end loop;
      for I in Item.Entries'Range loop
         if not Item.Entries (I).Used then
            Item.Entries (I) :=
              (Used => True, Base => Base, Length => Length,
               Readable => Rights.Readable,
               Writable => Rights.Writable,
               Executable => Rights.Executable,
               Backing => Backing, Node => Node, Offset => Offset,
               Copy_On_Write => False);
            Result := Success;
            return;
         end if;
      end loop;
      Result := No_Space;
   end Map;

   --  Remove [Base, Base+Length) from the table, keeping the parts of every
   --  overlapping area outside the range. Each overlap yields at most two
   --  remainder pieces; the caller's range itself is gone afterwards.
   procedure Split_Away (Item : in out Table; Base, Length : U64;
                         Result : out Status) is
      Removed : Natural := 0;
      --  One spare slot guarantees the two pieces per overlap always fit.
      Spare : Natural := 0;
   begin
      Result := Invalid_Argument;
      if Base + Length < Base then return; end if;
      for A of Item.Entries loop
         if A.Used and then Base < A.Base + A.Length and then
           A.Base < Base + Length
         then
            Removed := Removed + 1;
         end if;
      end loop;
      for A of Item.Entries loop
         if not A.Used then Spare := Spare + 1; end if;
      end loop;
      if Spare < Removed + 1 then Result := No_Space; return; end if;
      for I in Item.Entries'Range loop
         declare
            A : Area renames Item.Entries (I);
         begin
            if A.Used and then Base < A.Base + A.Length and then
              A.Base < Base + Length
            then
               declare
                  Low, High : Area := A;
               begin
                  --  Low keeps [A.Base, Base).
                  if A.Base < Base then
                     Low.Length := Base - A.Base;
                  else
                     Low.Used := False;
                     Low.Length := 0;
                  end if;
                  --  High keeps [Base+Length, A.Base + A.Length).
                  if Base + Length < A.Base + A.Length then
                     High.Base := Base + Length;
                     High.Length :=
                       A.Base + A.Length - (Base + Length);
                     High.Offset := A.Offset + (Base + Length - A.Base);
                  else
                     High.Used := False;
                     High.Length := 0;
                  end if;
                  if Low.Used and then High.Used then
                     A := High;
                     for J in Item.Entries'Range loop
                        if not Item.Entries (J).Used then
                           Item.Entries (J) := Low;
                           exit;
                        end if;
                     end loop;
                  elsif Low.Used then
                     A := Low;
                  else
                     A := High;
                  end if;
               end;
            end if;
         end;
      end loop;
      Result := Success;
   end Split_Away;

   --  Walk the range area by area: each step must start inside some area
   --  and jumps to that area's end. A gap or an early end leaves the range
   --  partially unmapped. Bounded: at most Max_Areas jumps.
   function Fully_Mapped (Item : Table; Base, Length : U64) return Boolean is
      Cursor : U64 := Base;
   begin
      if Length = 0 then return False; end if;
      while Cursor < Base + Length loop
         declare
            Next : U64 := 0;
         begin
            for A of Item.Entries loop
               if A.Used and then A.Base <= Cursor and then
                 Cursor < A.Base + A.Length
               then
                  Next := A.Base + A.Length;
                  exit;
               end if;
            end loop;
            if Next = 0 then return False; end if;
            Cursor := Next;
         end;
      end loop;
      return True;
   end Fully_Mapped;

   procedure Unmap (Item : in out Table; Base, Length : U64;
                    Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Length = 0 or else Base + Length < Base then return; end if;
      if not Fully_Mapped (Item, Base, Length) then
         Result := Not_Found;
         return;
      end if;
      Split_Away (Item, Base, Length, Result);
   end Unmap;

   procedure Protect (Item : in out Table; Base, Length : U64;
                      Rights : Memory.Virtual.Permissions;
                      Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Length = 0 or else Base + Length < Base or else
        Base mod Page_Size /= 0 or else Length mod Page_Size /= 0
      then
         return;
      end if;
      if not Fully_Mapped (Item, Base, Length) then
         Result := Not_Found;
         return;
      end if;
      --  Reserve space before mutating: the reinsertion below needs one
      --  free slot per changed area, two pieces each.
      declare
         Changed : Natural := 0;
         Spare : Natural := 0;
      begin
         for A of Item.Entries loop
            if A.Used and then Base < A.Base + A.Length and then
              A.Base < Base + Length
            then
               Changed := Changed + 1;
            end if;
         end loop;
         for A of Item.Entries loop
            if not A.Used then Spare := Spare + 1; end if;
         end loop;
         if Spare < Changed * 2 then Result := No_Space; return; end if;
      end;
      Split_Away (Item, Base, Length, Result);
      if Result /= Success then return; end if;
      for I in Item.Entries'Range loop
         if not Item.Entries (I).Used then
            Item.Entries (I) :=
              (Used => True, Base => Base, Length => Length,
               Readable => Rights.Readable,
               Writable => Rights.Writable,
               Executable => Rights.Executable,
               Backing => Anonymous, Node => 0, Offset => 0,
               Copy_On_Write => False);
            exit;
         end if;
      end loop;
      Result := Success;
   end Protect;

   function Fault (Item : Table; Address : U64; Write, Execute : Boolean)
                   return Status is
      I : constant Natural := Find (Item, Address);
   begin
      if I = 0 then return Not_Found; end if;
      declare
         A : Area renames Item.Entries (I);
      begin
         if Execute then
            if not A.Executable then return Permission_Denied; end if;
            return Success;
         end if;
         if Write then
            if A.Copy_On_Write then return Copy_On_Write; end if;
            if not A.Writable then return Permission_Denied; end if;
         else
            if not A.Readable then return Permission_Denied; end if;
         end if;
         return Success;
      end;
   end Fault;
end AxiomOS.Memory.VMA;
