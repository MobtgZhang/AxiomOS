package AxiomOS.Drivers.PCI_Interrupts is
   type Handler is access function return Boolean;
   procedure Enable_Queue (Config, Common, ISR, Capability, Table, Hardware_Id : U64;
                           Callback : not null Handler; Result : out Status);
   procedure Disable_Queue (Config, Capability : U64; Callback : not null Handler);
end AxiomOS.Drivers.PCI_Interrupts;
