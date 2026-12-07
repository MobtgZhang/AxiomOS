with AxiomOS.HAL.Console;
with AxiomOS.HAL.MMU;
with AxiomOS.Memory.Virtual;
with AxiomOS.Raw;
package body AxiomOS.Kernel.Views is
   use type U64;
   Owner_Offset : constant U64 := Memory.Virtual.Owner_Window / 2 ** 39 * 8;

   procedure Create (State : in out CPU_View; Pages : in out Memory.Physical.Allocator;
                     Template, Virtual_Base, Physical_Base, Length : U64;
                     Second_Offset, Second_Length : U64;
                     Transport_VA, Transport_PA, Transport_Length : U64; Result : out Status) is
      Kernel_Root, Dispatch_Root : U64;
      Cleanup : Status;
      function In_Owner_Window (Base, Bytes : U64) return Boolean is
        (Memory.Virtual.Valid_Range (Base, Bytes, False) and then Base >= Memory.Virtual.Owner_Window and then
         Base <= Memory.Virtual.Lower_Half_Limit and then Bytes - 1 <= Memory.Virtual.Lower_Half_Limit - Base and then
         Aligned (Base, Page_Size) and then Aligned (Bytes, Page_Size));
      procedure Map_Supervisor (Base, Frame, Bytes : U64) is
      begin
         for Index in 0 .. Bytes / Page_Size - 1 loop
            HAL.MMU.Map_Page (Pages, Kernel_Root, Base + Index * Page_Size, Frame + Index * Page_Size,
                              (True, True, False, False, False), Result);
            exit when Result /= Success;
         end loop;
      end Map_Supervisor;
   begin
      Result := Invalid_Argument;
      if State.Kernel_Root /= 0 or else Template = 0 or else
        not In_Owner_Window (Virtual_Base, Length) or else not In_Owner_Window (Transport_VA, Transport_Length) or else
        Second_Offset < Length or else Second_Offset > Memory.Virtual.Lower_Half_Limit - Virtual_Base or else
        not In_Owner_Window (Virtual_Base + Second_Offset, Second_Length) or else
        Transport_VA < Virtual_Base + Second_Offset + Second_Length or else
        Raw.Load64 (Template + Owner_Offset) /= 0 then
         return;
      end if;
      Memory.Physical.Allocate (Pages, 1, Page_Size, Memory.Physical.Page_Table, Kernel_Root, Result);
      if Result /= Success then return; end if;
      Raw.Zero (Kernel_Root, Page_Size);
      Map_Supervisor (Virtual_Base, Physical_Base, Length);
      if Result = Success then Map_Supervisor (Virtual_Base + Second_Offset, Physical_Base + Second_Offset, Second_Length); end if;
      if Result = Success then Map_Supervisor (Transport_VA, Transport_PA, Transport_Length); end if;
      if Result = Success then
         Memory.Physical.Allocate (Pages, 1, Page_Size, Memory.Physical.Page_Table, Dispatch_Root, Result);
      end if;
      if Result /= Success then
         HAL.MMU.Destroy (Pages, Kernel_Root);
         return;
      end if;
      State.Owner_Entry := Raw.Load64 (Kernel_Root + Owner_Offset);
      if State.Owner_Entry = 0 then
         Memory.Physical.Release (Pages, Dispatch_Root, 1, Cleanup);
         HAL.MMU.Destroy (Pages, Kernel_Root);
         Result := Corrupt;
         return;
      end if;
      Raw.Copy (Kernel_Root, Template, Page_Size);
      Raw.Store64 (Kernel_Root + Owner_Offset, State.Owner_Entry);
      State.Kernel_Root := Kernel_Root;
      State.Dispatch_Root := Dispatch_Root;
   end Create;

   function Idle_Root (State : CPU_View) return U64 is (State.Kernel_Root);

   function Bind (State : CPU_View; Process_Root : U64) return U64 is
   begin
      if State.Dispatch_Root = 0 or else Process_Root = 0 or else
        Raw.Load64 (Process_Root + Owner_Offset) /= 0 then
         HAL.Console.Panic ("invalid owner root binding");
      end if;
      Raw.Copy (State.Dispatch_Root, Process_Root, Page_Size);
      Raw.Store64 (State.Dispatch_Root + Owner_Offset, State.Owner_Entry);
      return State.Dispatch_Root;
   end Bind;
end AxiomOS.Kernel.Views;
