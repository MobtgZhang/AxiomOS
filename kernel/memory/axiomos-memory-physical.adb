with Ada.Unchecked_Conversion;
with AxiomOS.Raw;
with System;
package body AxiomOS.Memory.Physical is
   use type U64, U16;
   Page_Record_Bytes : constant U64 := Page_Record'Object_Size / System.Storage_Unit;
   type Page_Access is access all Page_Record;
   function To_Page is new Ada.Unchecked_Conversion (System.Address, Page_Access);

   function Page_At (State : in out Allocator; Area : Region; Index : Natural) return Page_Access is
     (if Area.Metadata_Base = 0 then State.Entries (Area.Offset + Index)'Unchecked_Access
      else To_Page (Raw.Address (Area.Metadata_Base + U64 (Index) * Page_Record_Bytes)));

   function Order_Of (Length : Positive) return Run_Order is
      Remaining : Natural := Length;
      Order : Run_Order := 0;
   begin
      while Remaining > 1 loop
         Remaining := Remaining / 2;
         Order := Order + 1;
      end loop;
      return Order;
   end Order_Of;

   procedure Push_Run (State : in out Allocator; Area : in out Region;
                       First : Natural; Length : Positive) is
      Head : Run_Index renames Area.Heads (Order_Of (Length));
   begin
      Page_At (State, Area, First).Run := (Length, No_Run, Head);
      Page_At (State, Area, First + Length - 1).Run.Length := Length;
      if Head /= No_Run then Page_At (State, Area, Head).Run.Previous := First; end if;
      Head := First;
   end Push_Run;

   procedure Remove_Run (State : in out Allocator; Area : in out Region; First : Natural) is
      Run : constant Free_Run := Page_At (State, Area, First).Run;
   begin
      if Run.Previous = No_Run then Area.Heads (Order_Of (Run.Length)) := Run.Next;
      else Page_At (State, Area, Run.Previous).Run.Next := Run.Next; end if;
      if Run.Next /= No_Run then Page_At (State, Area, Run.Next).Run.Previous := Run.Previous; end if;
   end Remove_Run;

   procedure Reset (State : in out Allocator) is
   begin
      State.Region_Count := 0;
      State.Total := 0;
      State.Available := 0;
      State.Inline_Used := 0;
      State.Emergency_Reserve := 0;
   end Reset;

   procedure Add_Region (State : in out Allocator; Base, Length : U64;
                         Result : out Status; In_Place : Boolean := False) is
      Pages, Reserved, Metadata_Base : U64 := 0;
   begin
      Result := Invalid_Argument;
      if not Fits (Base, Length) or else Base = 0 or else Length > U64'Last - Base or else
        not Aligned (Base, Page_Size) or else not Aligned (Length, Page_Size)
      then
         return;
      end if;
      for I in 1 .. State.Region_Count loop
         declare
            R : Region renames State.Regions (I);
         begin
            if Base < R.End_Address and then
              R.Base < Base + Length
            then
               Result := Already_Exists;
               return;
            end if;
         end;
      end loop;
      Pages := Length / Page_Size;
      Result := No_Space;
      if State.Region_Count = Max_Regions or else Pages > Max_Pages then return; end if;
      if In_Place then
         Reserved := (Pages * Page_Record_Bytes + Page_Size - 1) / Page_Size;
         if Reserved >= Pages then return; end if;
         Pages := Pages - Reserved;
         Metadata_Base := Base + Pages * Page_Size;
      elsif Pages > U64 (Inline_Pages - State.Inline_Used) then
         return;
      end if;
      if Pages > U64 (Max_Pages - State.Total) then return; end if;
      State.Region_Count := State.Region_Count + 1;
      declare
         Area : Region renames State.Regions (State.Region_Count);
      begin
         Area := (Base, Base + Length, Metadata_Base, Natural (Pages), State.Inline_Used, [others => No_Run]);
         if not In_Place then State.Inline_Used := State.Inline_Used + Natural (Pages); end if;
         for Index in 0 .. Area.Pages - 1 loop
            Page_At (State, Area, Index).Metadata := (Free, 0);
         end loop;
         Push_Run (State, Area, 0, Area.Pages);
      end;
      State.Total := State.Total + Natural (Pages);
      State.Available := State.Available + Natural (Pages);
      Result := Success;
   end Add_Region;

   procedure Allocate_Below (State : in out Allocator; Count : Positive;
                       Alignment, Limit : U64; Kind : Owner;
                       Address : out U64; Result : out Status; Minimum : U64 := 0) is
      Run, First, Run_End : Natural;
      Base, Start, Candidate, Padding : U64;
   begin
      Address := 0;
      Result := Invalid_Argument;
      if Kind = Free or else not Power_Of_Two (Alignment) or else
        Alignment < Page_Size or else Minimum >= Limit
      then
         return;
      end if;
      Result := Out_Of_Memory;
      if Count > State.Available then
         return;
      end if;
      if Kind in Process | User_Metadata | Page_Table and then
        State.Available - Count < State.Emergency_Reserve then return; end if;
      for I in 1 .. State.Region_Count loop
         declare
            Area : Region renames State.Regions (I);
         begin
            if Area.Base < Limit and then Area.End_Address > Minimum and then Count <= Area.Pages then
               for Order in Order_Of (Count) .. Order_Of (Area.Pages) loop
                  Run := Area.Heads (Order);
                  while Run /= No_Run loop
                     Run_End := Run + Page_At (State, Area, Run).Run.Length;
                     Base := Area.Base + U64 (Run) * Page_Size;
                     Candidate := U64'Max (Base, Minimum);
                     Padding := (Alignment - Candidate mod Alignment) mod Alignment;
                     if Candidate < Limit and then Padding < Limit - Candidate then
                        Start := Candidate + Padding;
                        Padding := (Start - Base) / Page_Size;
                        if Padding + U64 (Count) <= U64 (Run_End - Run) and then
                          U64 (Count) <= (Limit - Start) / Page_Size then
                           First := Run + Natural (Padding);
                           Remove_Run (State, Area, Run);
                           if First + Count < Run_End then
                              Push_Run (State, Area, First + Count, Run_End - First - Count);
                           end if;
                           if Run < First then Push_Run (State, Area, Run, First - Run); end if;
                           for Index in First .. First + Count - 1 loop
                              Page_At (State, Area, Index).Metadata := (Kind, 1);
                           end loop;
                           Address := Start;
                           State.Available := State.Available - Count;
                           Result := Success;
                           return;
                        end if;
                     end if;
                     Run := Page_At (State, Area, Run).Run.Next;
                  end loop;
               end loop;
            end if;
         end;
      end loop;
   end Allocate_Below;

   procedure Allocate (State : in out Allocator; Count : Positive;
                       Alignment : U64; Kind : Owner;
                       Address : out U64; Result : out Status) is
   begin
      Allocate_Below (State, Count, Alignment, U64'Last, Kind, Address, Result);
   end Allocate;

   function Locate (State : Allocator; Address : U64; Count : Positive)
                    return Natural is
   begin
      if not Aligned (Address, Page_Size) then
         return 0;
      end if;
      for I in 1 .. State.Region_Count loop
         declare
            R : Region renames State.Regions (I);
         begin
            if Address >= R.Base and then
              (Address - R.Base) / Page_Size < U64 (R.Pages) and then
              U64 (Count) <= U64 (R.Pages) - (Address - R.Base) / Page_Size
            then
               return I;
            end if;
         end;
      end loop;
      return 0;
   end Locate;

   function Contains (State : Allocator; Address : U64) return Boolean is
     (Locate (State, Address, 1) /= 0);

   procedure Return_Run (State : in out Allocator; Area : in out Region;
                         First, Limit : Natural) is
      Start : Natural := First;
      Stop : Natural := Limit;
   begin
      if First > 0 and then Page_At (State, Area, First - 1).Metadata.Kind = Free then
         Start := First - Page_At (State, Area, First - 1).Run.Length;
         Remove_Run (State, Area, Start);
      end if;
      if Limit < Area.Pages and then Page_At (State, Area, Limit).Metadata.Kind = Free then
         Stop := Limit + Page_At (State, Area, Limit).Run.Length;
         Remove_Run (State, Area, Limit);
      end if;
      Push_Run (State, Area, Start, Stop - Start);
   end Return_Run;

   procedure Release (State : in out Allocator; Address : U64;
                      Count : Positive; Result : out Status) is
      Index : constant Natural := Locate (State, Address, Count);
      First, Released : Natural;
   begin
      Result := Invalid_Argument;
      if Index = 0 then return; end if;
      First := Natural ((Address - State.Regions (Index).Base) / Page_Size);
      for I in First .. First + Count - 1 loop
         declare
            Metadata : Page_Metadata renames Page_At (State, State.Regions (Index), I).Metadata;
         begin
            if Metadata.Kind = Free or else Metadata.References = 0 then return; end if;
         end;
      end loop;
      Released := No_Run;
      for Page in First .. First + Count - 1 loop
         declare
            Metadata : Page_Metadata renames Page_At (State, State.Regions (Index), Page).Metadata;
         begin
            Metadata.References := Metadata.References - 1;
            if Metadata.References = 0 then
               Metadata.Kind := Free;
               if Released = No_Run then Released := Page; end if;
            elsif Released /= No_Run then
               Return_Run (State, State.Regions (Index), Released, Page);
               State.Available := State.Available + Page - Released;
               Released := No_Run;
            end if;
         end;
      end loop;
      if Released /= No_Run then
         Return_Run (State, State.Regions (Index), Released, First + Count);
         State.Available := State.Available + First + Count - Released;
      end if;
      Result := Success;
   end Release;

   procedure Retain (State : in out Allocator; Address : U64;
                     Result : out Status) is
      Area : constant Natural := Locate (State, Address, 1);
      Index : Natural;
   begin
      Result := Invalid_Argument;
      if Area = 0 then return; end if;
      Index := Natural ((Address - State.Regions (Area).Base) / Page_Size);
      declare
         Metadata : Page_Metadata renames Page_At (State, State.Regions (Area), Index).Metadata;
      begin
         if Metadata.Kind = Free then return; end if;
         if Metadata.References = U16'Last then Result := No_Space; return; end if;
         Metadata.References := Metadata.References + 1;
      end;
      Result := Success;
   end Retain;
end AxiomOS.Memory.Physical;
